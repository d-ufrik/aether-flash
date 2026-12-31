import AppKit
import Charts
import SwiftUI

enum FlashPage: String, CaseIterable, Identifiable {
    case overview = "Overview"
    case usage = "Usage"
    case models = "Models"
    case agents = "Agents"
    case settings = "Settings"

    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .overview: "gauge.medium"
        case .usage: "chart.bar"
        case .models: "cube.box"
        case .agents: "terminal"
        case .settings: "gearshape"
        }
    }
}

enum AgentsSubtab: String, CaseIterable, Identifiable {
    case tasks = "Tasks"
    case tools = "Tools"
    case terminal = "Terminal"

    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .tasks: "checklist"
        case .tools: "cpu"
        case .terminal: "terminal"
        }
    }
}

struct BannerNotice: Equatable {
    enum Kind { case info, success, error }
    let kind: Kind
    let text: String
}

/// Single shared @MainActor store used by both the menu bar and the native
/// console window. Eliminates duplicate polling and pauses heavy Usage/Catalog
/// fetches when the main window is hidden.
@MainActor
final class FlashAppStore: ObservableObject {
    @Published var page: FlashPage = .overview
    @Published var agentsTab: AgentsSubtab = .tasks
    @Published var isWindowVisible = false

    @Published var health: FlashHealth?
    @Published var hardware: HostHardware?
    @Published var engine: EngineStatus?
    @Published var enginePackages: EnginePackageInventory?
    @Published var catalog: [CatalogModel] = []
    @Published var recommendation: CatalogRecommendation?
    @Published var summary: UsageSummary?
    @Published var byModel: [UsageAggregate] = []
    @Published var byClient: [UsageAggregate] = []
    @Published var series: [UsageAggregate] = []
    @Published var usageTruncated = false
    @Published var traces: [UsageTrace] = []
    @Published var settings: FlashSettings?
    @Published var networkStatus: NetworkStatus?
    @Published var isTogglingLAN = false
    @Published var downloads: [String: ModelDownload] = [:]
    @Published var pendingDownloads: Set<String> = []

    var hasModelFeed: Bool {
        guard let url = settings?.cdnBaseURL else { return false }
        return URL(string: url)?.host.map { !$0.hasSuffix(".invalid") } ?? false
    }

    var displayVersion: String? {
        if let bundleVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           !bundleVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return bundleVersion
        }
        if let routerVersion = health?.version, !routerVersion.isEmpty {
            return routerVersion
        }
        return nil
    }

    // Usage filter state
    @Published var range = "24h"
    @Published var search = ""
    @Published var traceStatus = ""
    @Published var traceOffset = 0

    // Settings draft state
    @Published var modelDirectory = ""
    @Published var contextLimit = ""
    @Published var concurrentRequests = "4"
    @Published var allowLAN: Bool

    // Feedback & UI state
    @Published var notice: BannerNotice?
    @Published var isRefreshing = false
    @Published var isPreparingCommand = false
    @Published var modelActionInProgress = false
    @Published var copiedAgent: String?
    @Published var installedExternalAgents: [String: Bool] = [:]
    @Published var autoStartModelAlias: String? = nil
    @Published var pendingLaunchAgent: String? = nil
    @Published var isStartingForLaunch = false
    @Published var showFirstRunDownloadSheet = false
    @Published var zshCLIInstalled: Bool = ShellIntegration.isInstalled(in: .zsh)
    @Published var bashCLIInstalled: Bool = ShellIntegration.isInstalled(in: .bash)
    @Published var autoInstallDelegateSkill: Bool = DelegateSkillManager.autoInstallEnabled
    @Published var delegateSkillInstalled: Bool = DelegateSkillManager.isInstalled
    let bonjour = FlashBonjourManager()
    @Published var peersStatus: PeersStatusResponse?
    @Published var localNodeNameDraft = ""
    @Published var peerActionInProgress = false
    @Published var allowAgentEngineControl: Bool = true
    @Published var saveAgentConsoleOutput: Bool = true

    func refreshShellCLIStatus() {
        zshCLIInstalled = ShellIntegration.isInstalled(in: .zsh)
        bashCLIInstalled = ShellIntegration.isInstalled(in: .bash)
        delegateSkillInstalled = DelegateSkillManager.isInstalled
    }

    func setAutoInstallDelegateSkill(_ enabled: Bool) {
        DelegateSkillManager.autoInstallEnabled = enabled
        autoInstallDelegateSkill = enabled
        if enabled && !DelegateSkillManager.isInstalled {
            do {
                try DelegateSkillManager.install()
                showNotice(.success, "Installed aether-flash-delegate skill in ~/.agents/skills/.", autoDismiss: true)
            } catch {
                showNotice(.error, error.localizedDescription)
            }
        }
        delegateSkillInstalled = DelegateSkillManager.isInstalled
    }

    func installShellCLI(profiles: [ShellProfile]) {
        do {
            try ShellIntegration.install(in: profiles)
            refreshShellCLIStatus()
            let names = profiles.map(\.displayName).joined(separator: " and ")
            showNotice(.success, "Installed `aether-flash` command in \(names). Open a new terminal and run `aether-flash codex`.", autoDismiss: true)
        } catch {
            showNotice(.error, "Could not update shell profile: \(error.localizedDescription)")
        }
    }

    func removeShellCLI(profiles: [ShellProfile]) {
        do {
            try ShellIntegration.uninstall(from: profiles)
            refreshShellCLIStatus()
            showNotice(.info, "Removed `aether-flash` CLI from shell profiles.", autoDismiss: true)
        } catch {
            showNotice(.error, "Could not update shell profile: \(error.localizedDescription)")
        }
    }

    private var autoStartAttempted = false
    private var firstRunChecked = false
    private var showingRefreshError = false
    private var noticeDismissTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?

    let client: FlashClient
    let router: RouterProcess
    let terminal = TerminalWorkspace()
    let delegatedTasks = DelegatedTasksStore()
    var onLaunchPi: (() -> Void)?

    init(client: FlashClient, router: RouterProcess) {
        self.client = client
        self.router = router
        self.allowLAN = router.allowLAN
        self.installedExternalAgents = Self.probeInstalledAgents()
        self.autoStartModelAlias = Self.loadAutoStartAlias(from: router.supportDir)
        self.allowAgentEngineControl = Self.loadAgentControlFlag(from: router.supportDir, key: "allow_agent_engine_control", default: true)
        self.saveAgentConsoleOutput = Self.loadAgentControlFlag(from: router.supportDir, key: "save_console_output", default: true)
    }

    private static func agentControlFileURL(in supportDir: URL) -> URL {
        supportDir.appendingPathComponent("agent_control.json")
    }

    private static func loadAgentControlFlag(from supportDir: URL, key: String, default defaultValue: Bool) -> Bool {
        let url = agentControlFileURL(in: supportDir)
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let value = obj[key] as? Bool else {
            return defaultValue
        }
        return value
    }

    private func writeAgentControlConfig() {
        let url = Self.agentControlFileURL(in: router.supportDir)
        let payload: [String: Any] = [
            "allow_agent_engine_control": allowAgentEngineControl,
            "save_console_output": saveAgentConsoleOutput,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]) {
            try? data.write(to: url, options: .atomic)
        }
    }

    func setAllowAgentEngineControl(_ enabled: Bool) {
        allowAgentEngineControl = enabled
        writeAgentControlConfig()
        showNotice(
            .info,
            enabled
                ? "Agents can now start, stop, and restart the local model via `aether-flash`."
                : "Agent engine control disabled (`aether-flash start|stop|restart` blocked; `status` remains allowed).",
            autoDismiss: true
        )
    }

    func setSaveAgentConsoleOutput(_ enabled: Bool) {
        saveAgentConsoleOutput = enabled
        writeAgentControlConfig()
        showNotice(
            .info,
            enabled
                ? "Delegated Aether Pi runs will now save full terminal output to CONSOLE.out in each task folder."
                : "Disabled CONSOLE.out capture for future delegated tasks.",
            autoDismiss: true
        )
    }

    private static func autoStartFileURL(in supportDir: URL) -> URL {
        supportDir.appendingPathComponent("autostart.json")
    }

    private static func onboardingFileURL(in supportDir: URL) -> URL {
        supportDir.appendingPathComponent("onboarding.json")
    }

    private var hasSeenFirstRunOnboarding: Bool {
        FileManager.default.fileExists(atPath: Self.onboardingFileURL(in: router.supportDir).path)
    }

    func markFirstRunOnboardingSeen() {
        let url = Self.onboardingFileURL(in: router.supportDir)
        let payload: [String: Any] = ["seen": true, "version": displayVersion ?? "unknown"]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]) {
            try? data.write(to: url, options: .atomic)
        }
    }

    private func maybePromptFirstRunDownload() {
        guard !firstRunChecked else { return }
        // Wait until both catalog and settings are loaded so hasModelFeed is accurate.
        guard !catalog.isEmpty, settings != nil else { return }
        firstRunChecked = true
        guard !hasSeenFirstRunOnboarding else { return }
        // Only show on first run when no model is installed and no download is already running.
        let hasInstalledModel = catalog.contains { $0.installed == true }
        let hasActiveDownload = downloads.values.contains { $0.isActive }
        guard !hasInstalledModel, !hasActiveDownload else {
            markFirstRunOnboardingSeen()
            return
        }
        guard hasModelFeed, preferredModelToDownload != nil, pendingLaunchAgent == nil else { return }
        showFirstRunDownloadSheet = true
    }

    private static func loadAutoStartAlias(from supportDir: URL) -> String? {
        let url = autoStartFileURL(in: supportDir)
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String],
              let alias = obj["alias"], !alias.isEmpty else {
            return nil
        }
        return alias
    }

    func setAutoStartModel(_ model: CatalogModel, enabled: Bool) {
        let url = Self.autoStartFileURL(in: router.supportDir)
        if enabled {
            // Strictly single-model: replacing the single stored alias disables any previous model.
            autoStartModelAlias = model.alias
            let payload = ["alias": model.alias, "engine_id": model.engineId]
            if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]) {
                try? data.write(to: url, options: .atomic)
            }
            showNotice(.success, "\(Self.displayName(for: model)) will run automatically when Aether Flash starts.", autoDismiss: true)
        } else if autoStartModelAlias == model.alias {
            autoStartModelAlias = nil
            try? FileManager.default.removeItem(at: url)
            showNotice(.info, "Run on startup disabled.", autoDismiss: true)
        }
    }

    private func runAutoStartIfConfigured() async {
        guard !autoStartAttempted else { return }
        guard let targetAlias = autoStartModelAlias, !catalog.isEmpty else { return }
        autoStartAttempted = true
        let phase = engine?.phase ?? "stopped"
        guard phase == "stopped" else { return }
        guard let match = catalog.first(where: { $0.alias == targetAlias && $0.installed == true }) else { return }
        await startModel(match)
    }

    var installedValidatedModels: [CatalogModel] {
        catalog.filter { $0.eligibleOnHost && $0.installed == true && $0.validated == true }
    }

    var hasUnsavedSettings: Bool {
        let savedDir = settings?.modelsDir ?? ""
        let savedCtx = settings?.defaultMaxContext.map { "\($0)" } ?? ""
        let savedConc = settings?.defaultMaxConcurrentRequests.map { "\($0)" } ?? "4"
        return modelDirectory != savedDir
            || contextLimit != savedCtx
            || concurrentRequests != savedConc
    }

    func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            guard let self else { return }
            await self.refresh(forceAll: true)
            await self.runAutoStartIfConfigured()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { return }
                await self.refresh(forceAll: false)
            }
        }
    }

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    func showNotice(_ kind: BannerNotice.Kind, _ text: String, autoDismiss: Bool = false) {
        noticeDismissTask?.cancel()
        notice = BannerNotice(kind: kind, text: text)
        if autoDismiss {
            noticeDismissTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled else { return }
                if self?.notice?.text == text { self?.notice = nil }
            }
        }
    }

    func refresh(forceAll: Bool = false) async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            // Core status always refreshed (powers both menu bar and window)
            async let healthReq = client.health()
            async let engineReq = client.engineStatus()
            let (h, e) = try await (healthReq, engineReq)
            health = h
            engine = e

            if hardware == nil {
                hardware = try? await client.hardware()
            }

            // Only fetch heavier page-scoped endpoints when window is visible or forced
            if isWindowVisible || forceAll || catalog.isEmpty {
                async let catReq = client.catalog()
                async let pkgReq = client.enginePackages()
                async let recReq: CatalogRecommendation? = try? await client.catalogRecommendation()
                let (cat, pkg, rec) = try await (catReq, pkgReq, recReq)
                catalog = cat.models
                enginePackages = pkg
                if let rec { recommendation = rec }
            }

            if isWindowVisible && (page == .overview || page == .usage || forceAll) {
                summary = try await client.usageSummary(range: range)
            }

            if isWindowVisible && (page == .usage || forceAll) {
                async let mReq = client.usageByModel(range: range)
                async let cReq = client.usageByClient(range: range)
                async let sReq = client.usageSeries(range: range)
                async let tReq = client.traces(range: range, query: search, status: traceStatus, offset: traceOffset)
                let (m, c, s, t) = try await (mReq, cReq, sReq, tReq)
                byModel = m.rows
                byClient = c.rows
                series = s.rows
                usageTruncated = m.truncated || c.truncated || s.truncated
                traces = t
            }

            if isWindowVisible && page == .models {
                let jobs = try await client.modelDownloads()
                downloads = Dictionary(uniqueKeysWithValues: jobs.filter { $0.kind == "model" }.map { ($0.id, $0) })
            }

            if settings == nil || (isWindowVisible && (page == .overview || page == .models || page == .settings || forceAll)) {
                let loadDraft = page != .settings || settings == nil
                let fetched = try await client.settings()
                settings = fetched
                if loadDraft {
                    resetSettingsDrafts(from: fetched)
                }
                if let net = try? await client.networkStatus() {
                    networkStatus = net
                    if !isTogglingLAN {
                        allowLAN = net.lanEnabled
                    }
                }
                if let pStatus = try? await client.peers() {
                    peersStatus = pStatus
                    if localNodeNameDraft.isEmpty {
                        localNodeNameDraft = pStatus.localNodeName
                    }
                }
                syncBonjourAdvertisement()
            }

            maybePromptFirstRunDownload()

            if showingRefreshError {
                notice = nil
                showingRefreshError = false
            }
        } catch {
            showNotice(.error, error.localizedDescription)
            showingRefreshError = true
        }
    }

    func resetSettingsDrafts(from fetched: FlashSettings? = nil) {
        let src = fetched ?? settings
        modelDirectory = src?.modelsDir ?? ""
        contextLimit = src?.defaultMaxContext.map { "\($0)" } ?? ""
        concurrentRequests = src?.defaultMaxConcurrentRequests.map { "\($0)" } ?? "4"
    }

    func syncBonjourAdvertisement() {
        let lanOn = networkStatus?.lanEnabled ?? allowLAN
        let port = Int(networkStatus?.lanPort ?? 8281)
        let nodeName = peersStatus?.localNodeName ?? localNodeNameDraft
        let version = health?.version ?? (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.6")
        let activeModel = engine?.phase == "ready" ? (shortModelName(forEngineId: engine?.model) ?? engine?.model) : nil
        let ctx = engine?.effectiveContextTokens.map { Int($0) }
        let slots = Int(settings?.defaultMaxConcurrentRequests ?? 4)
        bonjour.updateAdvertisement(
            lanEnabled: lanOn,
            port: port,
            nodeName: nodeName,
            version: version,
            model: activeModel,
            contextLength: ctx,
            slots: slots
        )
    }

    /// Mint or reuse a dedicated `inference`-scoped peer key (`peer.key`, 0600) — never grants admin access.
    func copyPeerKey() async {
        let keyURL = router.supportDir.appendingPathComponent("peer.key")
        if let existing = try? String(contentsOf: keyURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
           existing.hasPrefix("sk-flash-"), existing.count == 41 {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(existing, forType: .string)
            showNotice(.success, "Copied inference-scoped Peer Key to clipboard (read-only inference; no admin access).", autoDismiss: true)
            return
        }
        do {
            let key = try await client.createKey(name: "flash-peer", scope: "inference")
            try? Data((key + "\n").utf8).write(to: keyURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(key, forType: .string)
            showNotice(.success, "Created and copied inference-scoped Peer Key to clipboard.", autoDismiss: true)
        } catch {
            showNotice(.error, "Could not create Peer Key: \(error.localizedDescription)")
        }
    }

    func setRoutingMode(_ mode: String) async {
        guard !peerActionInProgress else { return }
        peerActionInProgress = true
        defer { peerActionInProgress = false }
        do {
            peersStatus = try await client.updatePeers(routingMode: mode)
            showNotice(.success, "Routing mode updated to \(Self.routingModeLabel(mode)).", autoDismiss: true)
        } catch {
            showNotice(.error, "Could not update routing mode: \(error.localizedDescription)")
        }
    }

    func saveLocalNodeName() async {
        let cleaned = localNodeNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, !peerActionInProgress else { return }
        peerActionInProgress = true
        defer { peerActionInProgress = false }
        do {
            peersStatus = try await client.updatePeers(localNodeName: cleaned)
            syncBonjourAdvertisement()
            showNotice(.success, "Node name saved as \"\(cleaned)\".", autoDismiss: true)
        } catch {
            showNotice(.error, "Could not save node name: \(error.localizedDescription)")
        }
    }

    func connectPeer(name: String, url: String, apiKey: String, slots: Int) async -> String? {
        guard !peerActionInProgress else { return "Another peer action is in progress." }
        peerActionInProgress = true
        defer { peerActionInProgress = false }
        do {
            let check = try await client.testPeer(url: url, apiKey: apiKey)
            if !check.healthy {
                return check.error ?? "Peer did not respond to /v1/models. Check Allow LAN connections and Peer Key."
            }
            peersStatus = try await client.updatePeers(
                upsertPeer: (name: name, url: url, apiKey: apiKey, enabled: true, slots: slots)
            )
            showNotice(.success, "Connected to peer \"\(name)\" (\(check.model ?? "ready")).", autoDismiss: true)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func removePeer(name: String) async {
        guard !peerActionInProgress else { return }
        peerActionInProgress = true
        defer { peerActionInProgress = false }
        do {
            peersStatus = try await client.deletePeer(name: name)
            showNotice(.info, "Removed peer \"\(name)\".", autoDismiss: true)
        } catch {
            showNotice(.error, "Could not remove peer: \(error.localizedDescription)")
        }
    }

    static func routingModeLabel(_ mode: String) -> String {
        switch mode {
        case "remote_only": return "Remote Only"
        case "both_balanced": return "Both (Balanced)"
        case "both_round_robin": return "Both (Round Robin)"
        default: return "Local Only"
        }
    }

    func setLanEnabled(_ enabled: Bool) async {
        guard !isTogglingLAN else { return }
        isTogglingLAN = true
        defer { isTogglingLAN = false }
        allowLAN = enabled
        do {
            let status = try await client.setLanEnabled(enabled)
            networkStatus = status
            allowLAN = status.lanEnabled
            UserDefaults.standard.set(status.lanEnabled, forKey: "AetherFlashAllowLAN")
            if let url = status.lanURL {
                showNotice(.success, "LAN listener active at \(url) (local agents stay on loopback).", autoDismiss: true)
            } else {
                showNotice(.info, "LAN listener stopped. Aether Flash is loopback-only.", autoDismiss: true)
            }
        } catch {
            allowLAN = networkStatus?.lanEnabled ?? !enabled
            showNotice(.error, "Could not update LAN listener: \(error.localizedDescription)")
        }
    }

    func downloadModel(_ item: CatalogModel) async {
        guard pendingDownloads.insert(item.alias).inserted else { return }
        defer { pendingDownloads.remove(item.alias) }
        do {
            downloads[item.alias] = try await client.downloadModel(item.alias)
        } catch {
            showNotice(.error, error.localizedDescription)
        }
    }

    func cancelDownload(_ item: CatalogModel) async {
        do {
            try await client.cancelModelDownload(item.alias)
        } catch {
            showNotice(.error, error.localizedDescription)
        }
    }

    func deleteModel(_ item: CatalogModel) async {
        guard !modelActionInProgress else { return }
        modelActionInProgress = true
        defer { modelActionInProgress = false }
        do {
            try await client.deleteModel(item.alias)
            if autoStartModelAlias == item.alias {
                setAutoStartModel(item, enabled: false)
            }
            showNotice(.success, "Deleted \(Self.displayName(for: item)) (\(Self.quantLabel(for: item))).", autoDismiss: true)
            await refresh(forceAll: true)
        } catch {
            showNotice(.error, "Could not delete model: \(error.localizedDescription)")
        }
    }

    func clearAllInstalledModels() async {
        guard !modelActionInProgress else { return }
        modelActionInProgress = true
        defer { modelActionInProgress = false }
        let activeEngineId = engine?.model
        let activeRunning = ["starting", "ready", "recovering"].contains(engine?.phase ?? "")
        let installed = catalog.filter { $0.installed == true }
        var removed = 0
        var skippedActive = 0
        var lastError: String?
        for item in installed {
            if activeRunning && activeEngineId == item.engineId {
                skippedActive += 1
                continue
            }
            do {
                try await client.deleteModel(item.alias)
                if autoStartModelAlias == item.alias {
                    setAutoStartModel(item, enabled: false)
                }
                removed += 1
            } catch {
                lastError = error.localizedDescription
            }
        }
        await refresh(forceAll: true)
        if let err = lastError, removed == 0 {
            showNotice(.error, "Could not clear models: \(err)")
        } else if skippedActive > 0 {
            showNotice(.info, "Deleted \(removed) model(s). Stop the running model first to remove it as well.", autoDismiss: true)
        } else {
            showNotice(.success, "Deleted \(removed) downloaded model(s).", autoDismiss: true)
        }
    }

    func startModel(_ model: CatalogModel) async {
        guard !modelActionInProgress else { return }
        modelActionInProgress = true
        defer { modelActionInProgress = false }
        do {
            try await client.startModel(model.engineId, allowUnvalidatedCandidate: model.validated != true)
            showNotice(.info, "Starting \(Self.displayName(for: model))…", autoDismiss: true)
            await refresh(forceAll: true)
        } catch {
            showNotice(.error, error.localizedDescription)
        }
    }

    func stopModel() async {
        guard !modelActionInProgress else { return }
        modelActionInProgress = true
        defer { modelActionInProgress = false }
        do {
            try await client.stopModel()
            showNotice(.info, "Stopping active model…", autoDismiss: true)
            await refresh(forceAll: true)
        } catch {
            showNotice(.error, error.localizedDescription)
        }
    }

    func switchModel(_ model: CatalogModel) async {
        guard !modelActionInProgress else { return }
        modelActionInProgress = true
        defer { modelActionInProgress = false }
        do {
            try await client.stopModel()
            try await client.startModel(model.engineId, allowUnvalidatedCandidate: model.validated != true)
            showNotice(.info, "Starting \(Self.displayName(for: model))…", autoDismiss: true)
            await refresh(forceAll: true)
        } catch {
            await refresh(forceAll: true)
            showNotice(.error, "Could not switch models: \(error.localizedDescription)")
        }
    }

    var preferredStartModel: CatalogModel? {
        if let activeId = engine?.model,
           let match = catalog.first(where: { $0.engineId == activeId && $0.installed == true }) {
            return match
        }
        if let autoAlias = autoStartModelAlias,
           let match = catalog.first(where: { $0.alias == autoAlias && $0.installed == true }) {
            return match
        }
        if let primary = recommendation?.primary, primary.installed == true {
            return primary
        }
        return catalog.first(where: { $0.eligibleOnHost && $0.installed == true })
    }

    func startPreferredModel() async {
        guard let target = preferredStartModel else { return }
        await startModel(target)
    }

    func restartActiveModel() async {
        guard let target = preferredStartModel else { return }
        await switchModel(target)
    }

    func shortModelName(forEngineId engineId: String?) -> String? {
        guard let raw = engineId?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        if let match = catalog.first(where: { $0.engineId == raw }) {
            return match.family
        }
        let withoutRepo = raw.split(separator: "/").last.map(String.init) ?? raw
        let withoutQuant = withoutRepo.split(separator: ":").first.map(String.init) ?? withoutRepo
        var clean = withoutQuant
        for suffix in ["-Ora-GGUF", "-GGUF", "-gguf", "-MLX", "-mlx"] {
            if clean.hasSuffix(suffix) {
                clean = String(clean.dropLast(suffix.count))
            }
        }
        return clean.isEmpty ? raw : clean
    }

    var activeShortModelName: String? {
        shortModelName(forEngineId: engine?.model)
    }

    func saveSettings() async {
        guard let concurrency = UInt32(concurrentRequests), (1...64).contains(concurrency) else {
            showNotice(.error, "Enter a number of concurrent requests from 1 to 64.")
            return
        }
        guard contextLimit.isEmpty || (UInt32(contextLimit).map { $0 >= 1024 } ?? false) else {
            showNotice(.error, "Enter a context size of at least 1,024 tokens, or leave blank for Automatic.")
            return
        }
        var update = FlashSettingsUpdate(
            modelsDir: modelDirectory,
            defaultMaxConcurrentRequests: concurrency
        )
        if !contextLimit.isEmpty { update.defaultMaxContext = UInt32(contextLimit) }
        else { update.resetDefaultMaxContext = true }
        do {
            try await client.updateSettings(update)
            let fresh = try await client.settings()
            settings = fresh
            resetSettingsDrafts(from: fresh)
            showNotice(.success, "Settings saved. Restart the active model for new limits (or restart Flash for model-folder changes).", autoDismiss: true)
        } catch {
            showNotice(.error, error.localizedDescription)
        }
    }

    private func prepareAgentLaunch(_ agent: String) async throws -> (env: [String: String], shellCommand: String) {
        guard ["codex", "claude", "opencode", "hermes", "pi"].contains(agent),
              let cli = Bundle.main.url(forAuxiliaryExecutable: "aether-flash"),
              FileManager.default.isExecutableFile(atPath: cli.path) else {
            throw NSError(domain: "AetherFlash", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unable to locate the bundled Flash launcher."])
        }
        guard let localAddress = router.localBindAddress else {
            throw NSError(domain: "AetherFlash", code: 3, userInfo: [NSLocalizedDescriptionKey: "Agent launch requires a loopback or wildcard bind address. Update Network access in Settings and restart Flash."])
        }
        _ = try await client.health()
        let keyFile = router.supportDir.appendingPathComponent("agent-\(agent).key")
        let existing = try? String(contentsOf: keyFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let valid: Bool
        if let existing, existing.hasPrefix("sk-flash-") {
            valid = try await client.validateKey(existing)
        } else { valid = false }
        if !valid {
            let keyLabel = agent == "pi" ? "aether-pi" : "flash-\(agent)"
            let fresh = try await client.createKey(name: keyLabel, scope: "inference")
            if FileManager.default.fileExists(atPath: keyFile.path) { try FileManager.default.removeItem(at: keyFile) }
            guard FileManager.default.createFile(atPath: keyFile.path, contents: Data(fresh.utf8), attributes: [.posixPermissions: 0o600]) else {
                throw NSError(domain: "AetherFlash", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not save the agent key. Check Flash data folder permissions."])
            }
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyFile.path)
        func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let env: [String: String] = [
            "AETHER_FLASH_BIND": localAddress,
            "AETHER_FLASH_DATA_DIR": router.supportDir.path,
            "AETHER_FLASH_API_KEY_FILE": keyFile.path,
        ]
        let cliSubcommand = agent == "pi" ? "aether-pi" : agent
        let command = "AETHER_FLASH_BIND=\(quote(localAddress)) AETHER_FLASH_DATA_DIR=\(quote(router.supportDir.path)) AETHER_FLASH_API_KEY_FILE=\(quote(keyFile.path)) \(quote(cli.path)) \(cliSubcommand)"
        return (env, command)
    }

    static func agentDisplayName(_ agent: String) -> String {
        switch agent {
        case "pi", "aether-pi": "Aether Pi"
        case "opencode": "OpenCode"
        case "antigravity", "agy": "Antigravity (agy)"
        default: agent.capitalized
        }
    }

    var preferredModelToStart: CatalogModel? {
        let installed = catalog.filter { $0.installed == true }
        if let autoAlias = autoStartModelAlias,
           let match = installed.first(where: { $0.alias == autoAlias }) {
            return match
        }
        if let recAlias = recommendation?.primary?.alias,
           let match = installed.first(where: { $0.alias == recAlias }) {
            return match
        }
        return installed.first
    }

    var preferredModelToDownload: CatalogModel? {
        let isQwen4Ora: (CatalogModel) -> Bool = { m in
            m.family == "Qwen4-35B-A3B" && (m.alias.lowercased().contains("ora") || m.engineId.lowercased().contains("ora"))
        }
        // Always prioritize our best-tested Qwen4 Ora model for this Mac first.
        if let recAlias = recommendation?.primary?.alias,
           let match = catalog.first(where: { $0.alias == recAlias && isQwen4Ora($0) }) {
            return match
        }
        let hostMem = hardware?.totalMemoryGB ?? 24
        let preferredOraAlias = hostMem <= 16 ? "flash__qwen4-35b-a3b-ora-26bpw" : "flash__qwen4-35b-a3b-ora-35bpw"
        if let exact = catalog.first(where: { $0.alias == preferredOraAlias && $0.eligibleOnHost }) {
            return exact
        }
        if let anyEligibleOra = catalog.first(where: { isQwen4Ora($0) && $0.eligibleOnHost }) {
            return anyEligibleOra
        }
        if let recAlias = recommendation?.primary?.alias,
           let match = catalog.first(where: { $0.alias == recAlias }) {
            return match
        }
        return catalog.first
    }

    func copyAgentCommand(_ agent: String) async {
        guard !isPreparingCommand else { return }
        isPreparingCommand = true
        defer { isPreparingCommand = false }
        let display = Self.agentDisplayName(agent)
        let cliSubcommand = agent == "pi" ? "aether-pi" : agent
        let command: String
        if ShellIntegration.isInstalledAnywhere {
            command = "aether-flash \(cliSubcommand)"
        } else if let cli = Bundle.main.url(forAuxiliaryExecutable: "aether-flash"),
                  FileManager.default.isExecutableFile(atPath: cli.path) {
            let quoted = "'" + cli.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
            command = "\(quoted) \(cliSubcommand)"
        } else {
            command = "aether-flash \(cliSubcommand)"
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
        copiedAgent = agent
        showNotice(.success, "Copied `\(command)` for \(display). Paste it in your terminal.", autoDismiss: true)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.8))
            if self?.copiedAgent == agent { self?.copiedAgent = nil }
        }
    }

    func startModelAndLaunch(model: CatalogModel, agent: String) async {
        guard !isStartingForLaunch else { return }
        isStartingForLaunch = true
        defer { isStartingForLaunch = false }
        await startModel(model)
        // Wait for Splash engine to reach ready, polling status every 1s.
        for _ in 0..<180 {
            if pendingLaunchAgent == nil { return }
            if let status = try? await client.engineStatus() {
                engine = status
                if status.phase == "ready" {
                    pendingLaunchAgent = nil
                    await launchAgentInTerminal(agent)
                    return
                }
                if status.phase == "failed" || status.phase == "stopped" {
                    showNotice(.error, status.error ?? "Model failed to start.")
                    return
                }
            }
            try? await Task.sleep(for: .seconds(1))
        }
        showNotice(.error, "Timed out waiting for \(Self.displayName(for: model)) to start.")
    }

    func launchAgentInTerminal(_ agent: String) async {
        guard !isPreparingCommand else { return }
        let display = Self.agentDisplayName(agent)
        if engine?.phase != "ready" {
            pendingLaunchAgent = agent
            return
        }
        isPreparingCommand = true
        defer { isPreparingCommand = false }
        do {
            let prepared = try await prepareAgentLaunch(agent)
            if terminal.sessions.isEmpty {
                terminal.openShell()
            }
            let cliSubcommand = agent == "pi" ? "aether-pi" : agent
            terminal.openSession(
                title: display,
                subtitle: "aether-flash \(cliSubcommand)",
                command: prepared.shellCommand,
                extraEnv: prepared.env
            )
            page = .agents
            agentsTab = .terminal
        } catch {
            showNotice(.error, "Could not launch \(display): \(error.localizedDescription)")
        }
    }

    func copyAdminKey() {
        guard let key = client.apiKey, !key.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(key, forType: .string)
        showNotice(.info, "Copied admin API key to clipboard.", autoDismiss: true)
    }

    static func probeInstalledAgents() -> [String: Bool] {
        let searchPaths = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":").map(String.init)
            + ["/opt/homebrew/bin", "/usr/local/bin", "\(NSHomeDirectory())/.local/bin"]
        var result: [String: Bool] = ["pi": true] // Pi is bundled
        for agent in ["codex", "claude", "opencode", "hermes", "agy"] {
            var found = searchPaths.contains { dir in
                FileManager.default.isExecutableFile(atPath: "\(dir)/\(agent)")
            }
            if !found && agent == "agy" {
                let home = NSHomeDirectory()
                found = FileManager.default.fileExists(atPath: "\(home)/.gemini/antigravity")
                    || FileManager.default.fileExists(atPath: "/Applications/Antigravity.app")
            }
            result[agent] = found
        }
        return result
    }

    static func quantLabel(for model: CatalogModel) -> String {
        if let afterColon = model.engineId.split(separator: ":").dropFirst().last {
            if model.engineId.lowercased().contains("ora-gguf") {
                return "Ora-\(afterColon)"
            }
            return String(afterColon)
        }
        if model.format.lowercased() == "mlx" {
            if model.engineId.lowercased().contains("4bit") { return "MLX 4-bit" }
            if model.engineId.lowercased().contains("8bit") { return "MLX 8-bit" }
            return "MLX"
        }
        return model.format.uppercased()
    }

    static func displayName(for model: CatalogModel) -> String {
        "\(model.family) (\(quantLabel(for: model)))"
    }

    static func plainDescription(for model: CatalogModel) -> String {
        if let short = model.shortDescription, !short.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return short
        }
        switch model.family {
        case "Qwen4-35B-A3B":
            return "Fast MoE coder & generalist with vision and long context (DFlash2)."
        case "Muse-Glimmer-1.5-30B":
            return "Strong reasoning & coding model with 1M context support (DFlash2)."
        case "Inkling-2-Mini":
            return "Compact low-memory MoE with image input for smaller Macs (DFlash2)."
        case "Qwen3.6-35B-A3B":
            return "High-throughput MoE tuned for fast decode on 16–24 GB Macs (DFlash2)."
        case "Ternary-Bonsai-2.5-27B", "Ternary Bonsai 2.5":
            return "Ultra-compact ternary 27B model for tight memory budgets (DFlash2)."
        default:
            return "Local DFlash2 model."
        }
    }
}

@MainActor
final class FlashWindow: NSObject, NSWindowDelegate {
    private let store: FlashAppStore
    private var window: NSWindow?

    init(store: FlashAppStore) {
        self.store = store
        super.init()
    }

    func show() { show(page: nil) }
    func showModels() { show(page: .models) }
    func showTasks() {
        store.agentsTab = .tasks
        show(page: .agents)
    }
    func showAgents(terminal: Bool = false) {
        if terminal { store.agentsTab = .terminal }
        show(page: .agents)
    }

    private func show(page: FlashPage?) {
        if let page { store.page = page }
        if let window {
            store.isWindowVisible = true
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            Task { await store.refresh(forceAll: true) }
            return
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 860, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.title = "Aether Flash"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.minSize = NSSize(width: 760, height: 580)
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName("AetherFlashConsoleV2")
        window.delegate = self
        window.center()
        window.contentView = NSHostingView(rootView: FlashConsoleView(store: store, terminal: store.terminal, delegatedTasks: store.delegatedTasks, bonjour: store.bonjour))
        self.window = window
        store.isWindowVisible = true
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        Task { await store.refresh(forceAll: true) }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        store.isWindowVisible = false
        sender.orderOut(nil)
        return false
    }
}

private struct FlashConsoleView: View {
    @ObservedObject var store: FlashAppStore
    @ObservedObject var terminal: TerminalWorkspace
    @ObservedObject var delegatedTasks: DelegatedTasksStore
    @ObservedObject var bonjour: FlashBonjourManager
    @State private var showAllModels = false
    @State private var showAllClients = false
    @State private var expandedTraceID: String?
    @State private var expandedModelID: String?
    @State private var expandedTaskID: String?
    @State private var taskFilter: String = "all"
    @State private var taskPage: Int = 0
    @State private var selectedVariantByFamily: [String: String] = [:]
    @State private var pendingSwitchModel: CatalogModel?
    @State private var pendingDeleteModel: CatalogModel?
    @State private var pendingDeleteTask: DelegatedTask?
    @State private var confirmingStopModel = false
    @State private var confirmingClearTraces = false
    @State private var confirmingClearTasks = false
    @State private var confirmingClearModels = false
    @State private var showingQuickStartCheatsheet = false
    @State private var highlightTerminalCLISection = false
    @State private var showingConnectPeerSheet = false
    @State private var peerDraftName = ""
    @State private var peerDraftURL = ""
    @State private var peerDraftKey = ""
    @State private var peerDraftSlots = 4
    @State private var peerConnectError: String?
    @State private var peerConnecting = false

    var body: some View {
        consoleDialogs
            .sheet(isPresented: Binding(
                get: { store.pendingLaunchAgent != nil },
                set: { if !$0 && !store.isStartingForLaunch { store.pendingLaunchAgent = nil } }
            )) {
                if let agent = store.pendingLaunchAgent {
                    startModelToLaunchSheet(agent: agent)
                }
            }
            .sheet(isPresented: Binding(
                get: { store.showFirstRunDownloadSheet && store.pendingLaunchAgent == nil },
                set: { presented in
                    if !presented {
                        store.showFirstRunDownloadSheet = false
                        store.markFirstRunOnboardingSeen()
                    }
                }
            )) {
                if let model = store.preferredModelToDownload {
                    firstRunDownloadSheet(model: model)
                }
            }
            .sheet(isPresented: $showingQuickStartCheatsheet) {
                quickStartCheatsheetSheet
            }
            .sheet(isPresented: $showingConnectPeerSheet) {
                connectPeerSheet
            }
            .onChange(of: store.page) { _, newPage in
                if newPage == .settings {
                    bonjour.startBrowsing()
                } else {
                    bonjour.stopBrowsing()
                }
            }
            .confirmationDialog(
                "Delete task session?",
                isPresented: Binding(
                    get: { pendingDeleteTask != nil },
                    set: { if !$0 { pendingDeleteTask = nil } }
                ),
                presenting: pendingDeleteTask
            ) { target in
                Button("Delete Task", role: .destructive) {
                    pendingDeleteTask = nil
                    if delegatedTasks.deleteTask(target) {
                        if expandedTaskID == target.id { expandedTaskID = nil }
                        store.showNotice(.success, "Deleted task \(target.id).", autoDismiss: true)
                    } else {
                        store.showNotice(.error, "Could not delete task \(target.id).")
                    }
                }
                Button("Cancel", role: .cancel) { pendingDeleteTask = nil }
            } message: { target in
                Text("Removes task-\(target.id) (logs, progress, and artifacts) from ~/.local/aether-flash.")
            }
    }

    private var consoleDialogs: some View {
        VStack(spacing: 0) {
            unifiedHeader
            if store.page == .agents {
                HStack {
                    Spacer(minLength: 0)
                    agentsInlineSwitcher
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 8)
                .background(Color(nsColor: .windowBackgroundColor))
                .overlay(alignment: .bottom) { hairline }
            }
            if store.page == .agents && store.agentsTab == .terminal {
                terminalPage
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        pageTitleRow
                        if let notice = store.notice {
                            noticeBanner(notice)
                        }
                        pageContent
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, store.page == .agents ? 18 : 14)
                    .padding(.bottom, store.page == .settings && store.hasUnsavedSettings ? 72 : 20)
                    .frame(maxWidth: 920, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .center)
                }
            }
            if store.page == .settings && store.hasUnsavedSettings {
                settingsSaveBar
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        .background(Color(nsColor: .windowBackgroundColor))
        .frame(minWidth: 760, minHeight: 580)
        .onChange(of: store.page) { _, newPage in
            if newPage == .agents && store.agentsTab == .terminal && terminal.sessions.isEmpty {
                terminal.openShell()
            }
            Task { await store.refresh(forceAll: false) }
        }
        .onChange(of: store.agentsTab) { _, newTab in
            if store.page == .agents && newTab == .terminal && terminal.sessions.isEmpty {
                terminal.openShell()
            }
        }
        .confirmationDialog(
            "Switch active model?",
            isPresented: Binding(
                get: { pendingSwitchModel != nil },
                set: { if !$0 { pendingSwitchModel = nil } }
            ),
            presenting: pendingSwitchModel
        ) { target in
            Button("Stop Current & Start \(target.family)", role: .destructive) {
                pendingSwitchModel = nil
                Task { await store.switchModel(target) }
            }
            Button("Cancel", role: .cancel) { pendingSwitchModel = nil }
        } message: { target in
            Text("Starting \(target.family) will stop \(store.activeShortModelName ?? "the active model"). If requests are active, Flash will ask you to retry.")
        }
        .confirmationDialog("Stop active model?", isPresented: $confirmingStopModel) {
            Button("Stop Model", role: .destructive) { Task { await store.stopModel() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Flash can stop the model when it has no active requests.")
        }
        .confirmationDialog(
            "Delete downloaded model?",
            isPresented: Binding(
                get: { pendingDeleteModel != nil },
                set: { if !$0 { pendingDeleteModel = nil } }
            ),
            presenting: pendingDeleteModel
        ) { target in
            Button("Delete \(target.family) (\(FlashAppStore.quantLabel(for: target)))", role: .destructive) {
                pendingDeleteModel = nil
                Task { await store.deleteModel(target) }
            }
            Button("Cancel", role: .cancel) { pendingDeleteModel = nil }
        } message: { target in
            Text("This removes the local model files for \(target.family) (\(FlashAppStore.quantLabel(for: target))) from disk. You can re-download it later from Models.")
        }
        .confirmationDialog("Clear finished tasks?", isPresented: $confirmingClearTasks) {
            Button("Clear Finished Tasks", role: .destructive) {
                let removed = delegatedTasks.clearFinishedTasks()
                store.showNotice(.success, "Cleared \(removed) finished task session(s) from ~/.local/aether-flash.", autoDismiss: true)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Deletes all completed, stopped, and failed task folders in ~/.local/aether-flash (including logs, sessions, and artifacts). Currently running tasks are preserved.")
        }
        .confirmationDialog("Delete all downloaded models?", isPresented: $confirmingClearModels) {
            Button("Delete Downloaded Models", role: .destructive) {
                Task { await store.clearAllInstalledModels() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes all downloaded local models from your Model Storage folder to free disk space. Any currently running model will be skipped until stopped.")
        }
        .confirmationDialog(
            "Clear raw request traces?",
            isPresented: $confirmingClearTraces
        ) {
            Button("Clear Traces", role: .destructive) {
                Task {
                    do {
                        try await store.client.deleteTraces(includeRollups: false)
                        store.traceOffset = 0
                        store.showNotice(.success, "Raw traces cleared. Hourly statistics were preserved.", autoDismiss: true)
                        await store.refresh(forceAll: true)
                    } catch {
                        store.showNotice(.error, error.localizedDescription)
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Raw request records will be deleted. Hourly usage statistics will remain intact.")
        }
    }

    // MARK: - Single-row native titlebar header (traffic lights inline, zero dead strip)
    private var unifiedHeader: some View {
        HStack(spacing: 8) {
            // Clearance for macOS traffic-light buttons on the same row
            Spacer().frame(width: 72)

            HStack(spacing: 7) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable().frame(width: 20, height: 20)
                    .clipShape(RoundedRectangle(cornerRadius: 4.5, style: .continuous))
                VStack(alignment: .leading, spacing: 0) {
                    Text("Aether Flash")
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    if let version = store.displayVersion {
                        Text("v\(version)")
                            .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .help("Aether Flash \(version)")
                    }
                }
            }

            Spacer(minLength: 4)

            // Compact cohesive segmented navigation tray (all labels always fully visible)
            HStack(spacing: 1) {
                ForEach(FlashPage.allCases) { page in
                    let active = store.page == page
                    Button { store.page = page } label: {
                        HStack(spacing: 4) {
                            Image(systemName: page.symbol)
                                .font(.system(size: 10.5, weight: .medium))
                            Text(page.rawValue)
                                .font(.system(size: 11, weight: active ? .semibold : .regular))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                            if page == .agents && !delegatedTasks.runningTasks.isEmpty {
                                let count = delegatedTasks.runningTasks.count
                                Text(count > 9 ? "9+" : "\(count)")
                                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 4.5)
                                    .padding(.vertical, 1)
                                    .background(Color(nsColor: .systemOrange), in: Capsule())
                            } else if page == .agents && terminal.hasRunningSessions {
                                Circle()
                                    .fill(Color(nsColor: .systemGreen))
                                    .frame(width: 5, height: 5)
                            } else if page == .settings && !store.zshCLIInstalled && !store.bashCLIInstalled {
                                Circle()
                                    .fill(Color(nsColor: .systemOrange))
                                    .frame(width: 6, height: 6)
                                    .help("Terminal CLI is not installed yet — click Settings to install")
                            }
                        }
                        .foregroundStyle(active ? Color.primary : Color.secondary)
                        .padding(.horizontal, 7.5)
                        .padding(.vertical, 4.5)
                        .background(
                            active
                                ? AnyShapeStyle(Color(nsColor: .controlAccentColor).opacity(0.18))
                                : AnyShapeStyle(Color.clear),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            .padding(2)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color(nsColor: .separatorColor).opacity(0.45), lineWidth: 1))

            Spacer(minLength: 4)

            HStack(spacing: 5) {
                Circle().fill(statusColor).frame(width: 7, height: 7)
                Text(statusLabel)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(Color(nsColor: .controlBackgroundColor), in: Capsule())
            .overlay(Capsule().strokeBorder(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 1))

            Button { showingQuickStartCheatsheet = true } label: {
                Image(systemName: "questionmark.circle")
                    .font(.system(size: 11.5, weight: .medium))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Quick-Start Cheatsheet")

            Button { Task { await store.refresh(forceAll: true) } } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(store.isRefreshing)
            .help("Refresh Flash status")
        }
        .padding(.trailing, 12)
        .frame(height: 44)
        .background(Color(nsColor: .windowBackgroundColor))
        .overlay(alignment: .bottom) { hairline }
    }

    private var agentsInlineSwitcher: some View {
        HStack(spacing: 2) {
            ForEach(AgentsSubtab.allCases) { tab in
                let active = store.agentsTab == tab
                Button {
                    store.agentsTab = tab
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: tab.symbol)
                            .font(.system(size: 11, weight: .medium))
                        Text(tab.rawValue)
                            .font(.system(size: 11.5, weight: active ? .semibold : .regular))
                        if tab == .tasks && !delegatedTasks.runningTasks.isEmpty {
                            let count = delegatedTasks.runningTasks.count
                            Text(count > 9 ? "9+" : "\(count)")
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 4.5)
                                .padding(.vertical, 1)
                                .background(Color(nsColor: .systemOrange), in: Capsule())
                        }
                        if tab == .terminal && terminal.hasRunningSessions {
                            Circle()
                                .fill(Color(nsColor: .systemGreen))
                                .frame(width: 5, height: 5)
                        }
                    }
                    .foregroundStyle(active ? Color.primary : Color.secondary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(
                        active
                            ? AnyShapeStyle(Color(nsColor: .controlAccentColor).opacity(0.18))
                            : AnyShapeStyle(Color.clear),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color(nsColor: .separatorColor).opacity(0.45), lineWidth: 1))
    }

    private var pageTitleRow: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(store.page.rawValue)
                    .font(.system(size: 20, weight: .semibold))
                    .tracking(-0.3)
                Text(pageSubtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if store.page == .usage {
                HStack(spacing: 6) {
                    Picker("Range", selection: Binding(
                        get: { store.range },
                        set: { store.range = $0; store.traceOffset = 0; Task { await store.refresh(forceAll: true) } }
                    )) {
                        Text("24h").tag("24h"); Text("7d").tag("7d"); Text("30d").tag("30d"); Text("All").tag("all")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 190)
                    Button("Export") { Task { await exportTraces() } }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Export traces as NDJSON")
                    Button("Clear", role: .destructive) { confirmingClearTraces = true }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Clear raw request traces")
                }
            } else if let active = store.activeShortModelName, store.engine?.phase == "ready" {
                Label(active, systemImage: "bolt.fill")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .lineLimit(1).truncationMode(.middle)
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .background(Color(nsColor: .systemGreen).opacity(0.12), in: Capsule())
                    .foregroundStyle(Color(nsColor: .systemGreen))
            }
        }
    }

    private var pageSubtitle: String {
        switch store.page {
        case .overview: "Engine status, hardware readiness, and recent activity."
        case .models: "Fast DFlash2 models matched to your Mac’s chip and memory."
        case .agents:
            store.agentsTab == .tasks
                ? "Background tasks delegated to Aether Flash by external coding agents."
                : "Launch bundled Aether Pi, connect installed coding tools, or use the built-in terminal."
        case .usage: "Local request traces and measured inference throughput."
        case .settings: "Network access, visible model folder, and runtime limits."
        }
    }

    @ViewBuilder private func noticeBanner(_ notice: BannerNotice) -> some View {
        let icon: String = switch notice.kind {
        case .info: "info.circle.fill"
        case .success: "checkmark.circle.fill"
        case .error: "exclamationmark.triangle.fill"
        }
        let tint: Color = switch notice.kind {
        case .info: .secondary
        case .success: Color(nsColor: .systemGreen)
        case .error: Color(nsColor: .systemRed)
        }
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(tint)
            Text(notice.text)
                .font(.system(size: 12))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button { store.notice = nil } label: {
                Image(systemName: "xmark").font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel("Dismiss message")
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 14)
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(tint.opacity(0.28), lineWidth: 1))
    }

    @ViewBuilder private var pageContent: some View {
        switch store.page {
        case .overview: overviewPage
        case .models: modelsPage
        case .agents:
            if store.agentsTab == .tasks {
                tasksPage
            } else {
                agentsPage
            }
        case .usage: usagePage
        case .settings: settingsPage
        }
    }

    // MARK: - Tasks (Background Tasks Delegated by External Coding Agents)
    private var tasksPage: some View {
        let running = delegatedTasks.runningTasks
        let completed = delegatedTasks.tasks.filter { $0.status == "completed" }
        let filtered: [DelegatedTask] = {
            switch taskFilter {
            case "running": return running
            case "completed": return completed
            case "ended": return delegatedTasks.tasks.filter { $0.status == "failed" || $0.status == "stopped" }
            default: return delegatedTasks.tasks
            }
        }()

        let pageSize = 10
        let totalPages = max(1, (filtered.count + pageSize - 1) / pageSize)
        let currentPage = min(max(taskPage, 0), totalPages - 1)
        let startIndex = currentPage * pageSize
        let endIndex = min(startIndex + pageSize, filtered.count)
        let pageItems = startIndex < endIndex ? Array(filtered[startIndex..<endIndex]) : []

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 0) {
                metricCell(
                    label: "Running",
                    value: "\(running.count)",
                    detail: running.isEmpty ? "No active workers" : Set(running.map(\.caller)).sorted().joined(separator: ", ")
                )
                verticalHairline
                metricCell(label: "Completed", value: "\(completed.count)", detail: "Results saved locally")
                verticalHairline
                metricCell(label: "Total Tasks", value: "\(delegatedTasks.tasks.count)", detail: "~/.local/aether-flash")
            }
            .fixedSize(horizontal: false, vertical: true)
            .flashTableSurface()

            HStack(spacing: 8) {
                Picker("Filter", selection: $taskFilter) {
                    Text("All").tag("all")
                    Text("Running").tag("running")
                    Text("Completed").tag("completed")
                    Text("Stopped / Failed").tag("ended")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 320)

                Spacer()

                if !running.isEmpty {
                    Button("Stop All (\(running.count))", role: .destructive) {
                        delegatedTasks.stopAllRunning()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Button("Refresh") { delegatedTasks.refresh() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }

            if filtered.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(delegatedTasks.tasks.isEmpty ? "No delegated tasks yet." : "No tasks match this filter.")
                        .font(.system(size: 13, weight: .semibold))
                    Text("Start a model in Aether Flash, then ask Antigravity (agy), Claude Code, Codex, Cursor, Hermes, or OpenCode to delegate a short, reachable task using any prompt below. Active tasks appear here and in the macOS menu bar.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .flashTableSurface(subtle: true)
            } else {
                let totalCount = delegatedTasks.tasks.count
                let sequenceByID: [String: Int] = Dictionary(
                    uniqueKeysWithValues: delegatedTasks.tasks.enumerated().map { idx, t in (t.id, totalCount - idx) }
                )
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(pageItems.enumerated()), id: \.element.id) { index, task in
                        if index > 0 { hairline }
                        delegatedTaskRow(task, sequenceNumber: sequenceByID[task.id] ?? 0)
                    }
                    if totalPages > 1 {
                        hairline
                        HStack(spacing: 10) {
                            Text("Showing \(startIndex + 1)–\(endIndex) of \(filtered.count)")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("Page \(currentPage + 1) / \(totalPages)")
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Button("Previous") {
                                taskPage = max(0, currentPage - 1)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(currentPage == 0)
                            Button("Next") {
                                taskPage = min(totalPages - 1, currentPage + 1)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(currentPage >= totalPages - 1)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                    }
                }
                .flashTableSurface()
            }

            delegationExamplePromptsSection
        }
        .onChange(of: taskFilter) { _, _ in
            taskPage = 0
        }
        .onAppear { delegatedTasks.refresh() }
    }

    private var delegationExamplePromptsSection: some View {
        let examples: [(tag: String, prompt: String)] = [
            ("Generate", "Ask Aether Flash to generate the rate-limiter module in src/rate_limiter.rs with unit tests."),
            ("Explore", "Tell Aether Flash to explore src/auth/ in read-only mode and map every endpoint and middleware."),
            ("Tests", "Delegate writing unit tests for parser.ts and validator.ts to Aether Flash while we work on the API."),
            ("Refactor", "Run this on Aether Flash: refactor the retry helper in client.py to use exponential backoff and verify tests pass."),
            ("Status", "Check my Aether Flash tasks and summarize what finished."),
            ("Stop", "Stop all running Aether Flash tasks."),
        ]

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("Example Prompts to Delegate")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Text("Say these in Antigravity (agy), Claude Code, Codex, Cursor, Hermes, or OpenCode")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)

            ForEach(Array(examples.enumerated()), id: \.offset) { _, ex in
                hairline
                HStack(spacing: 10) {
                    Text(ex.tag.uppercased())
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color(nsColor: .systemOrange))
                        .frame(width: 62, alignment: .leading)
                    Text("“\(ex.prompt)”")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(ex.prompt, forType: .string)
                        store.showNotice(.info, "Copied example prompt to clipboard.", autoDismiss: true)
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
            }
        }
        .flashTableSurface(subtle: true)
    }

    private func delegatedTaskRow(_ task: DelegatedTask, sequenceNumber: Int) -> some View {
        let isExpanded = expandedTaskID == task.id
        let dotColor: Color = switch task.status {
        case "running", "queued": Color(nsColor: .systemOrange)
        case "completed": Color(nsColor: .systemGreen)
        case "failed": Color(nsColor: .systemRed)
        default: .secondary
        }

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                Text("#\(sequenceNumber)")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 36, alignment: .trailing)
                Circle()
                    .fill(dotColor)
                    .frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(task.title)
                            .font(.system(size: 12.5, weight: .semibold))
                            .lineLimit(1)
                        Text(task.caller)
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color(nsColor: .systemOrange).opacity(0.14), in: Capsule())
                            .foregroundStyle(Color(nsColor: .systemOrange))
                        Text(task.status.uppercased())
                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(dotColor)
                        if task.readOnly {
                            Text("READ-ONLY")
                                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                    HStack(spacing: 10) {
                        Text("task-\(task.id)")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                        if let created = task.createdAt {
                            Text(FlashDateFormatter.localTimestamp(created))
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.tertiary)
                        }
                        if !task.artifactNames.isEmpty {
                            Text("\(task.artifactNames.count) artifact\(task.artifactNames.count == 1 ? "" : "s")")
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer(minLength: 8)

                Button(isExpanded ? "Hide" : "Details") {
                    expandedTaskID = isExpanded ? nil : task.id
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    delegatedTasks.openInFinder(task)
                } label: {
                    Image(systemName: "folder")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Reveal task directory in Finder")

                if task.isActive {
                    Button("Stop", role: .destructive) {
                        delegatedTasks.stopTask(task)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else {
                    Button(role: .destructive) {
                        pendingDeleteTask = task
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Delete this task session from ~/.local/aether-flash")
                }
            }

            if isExpanded {
                hairline
                VStack(alignment: .leading, spacing: 6) {
                    if !task.cwd.isEmpty {
                        detailRow("Workdir", value: task.cwd)
                    }
                    detailRow("Task Dir", value: task.taskDir.path)
                    if let model = task.model, !model.isEmpty {
                        detailRow("Model", value: model)
                    }
                    if let started = task.startedAt {
                        detailRow("Started", value: FlashDateFormatter.localTimestamp(started))
                    }
                    if let finished = task.finishedAt {
                        detailRow("Finished", value: FlashDateFormatter.localTimestamp(finished))
                    }
                    if let error = task.error, !error.isEmpty {
                        detailRow("Error", value: error)
                    }
                    if !task.artifactNames.isEmpty {
                        detailRow("Artifacts", value: task.artifactNames.joined(separator: ", "))
                    }
                    let result = task.resultText
                    let progress = task.progressText
                    if !result.isEmpty {
                        Text("RESULT.MD")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .padding(.top, 4)
                        Text(FlashDateFormatter.localizeEmbeddedUTCTimestamps(String(result.prefix(1600))))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if !progress.isEmpty {
                        Text("PROGRESS.MD")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .padding(.top, 4)
                        Text(FlashDateFormatter.localizeEmbeddedUTCTimestamps(String(progress.prefix(1200))))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.top, 4)
            }
        }
        .padding(13)
    }

    // MARK: - Overview (Operational Cockpit)
    private var overviewPage: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !store.zshCLIInstalled && !store.bashCLIInstalled {
                HStack(spacing: 10) {
                    Circle()
                        .fill(Color(nsColor: .systemOrange))
                        .frame(width: 7, height: 7)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Terminal CLI not installed yet")
                            .font(.system(size: 12, weight: .semibold))
                        Text("Install `aether-flash` in your shell profile to run `aether-flash codex`, `claude`, `hermes`, or `aether-pi` from any terminal.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Button("Cheatsheet") { showingQuickStartCheatsheet = true }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    Button("Configure Terminal") {
                        store.installShellCLI(profiles: [.zsh, .bash])
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(nsColor: .controlAccentColor))
                    .controlSize(.small)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .flashTableSurface(subtle: true)
            }

            // Primary Hero Panel: Active Model & Quick Actions
            VStack(alignment: .leading, spacing: 12) {
                sectionHeading("Inference Engine", trailing: store.engine?.phase.uppercased() ?? "CONNECTING")
                HStack(alignment: .center, spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(statusColor.opacity(0.14))
                            .frame(width: 40, height: 40)
                        Image(systemName: store.engine?.phase == "ready" ? "bolt.fill" : "bolt")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(statusColor)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(store.activeShortModelName ?? "No model running")
                            .font(.system(size: 15, weight: .semibold))
                        Text("\(store.enginePackages?.bundledVersion.map { "Splash \($0)" } ?? "Splash") · \(store.health?.engineTrack ?? "detecting track")")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    HStack(spacing: 8) {
                        if ["starting", "ready", "recovering"].contains(store.engine?.phase ?? "") {
                            Button("Stop Model") { confirmingStopModel = true }
                                .disabled(store.modelActionInProgress)
                                .buttonStyle(.bordered)
                        } else {
                            Button("Choose Model") { store.page = .models }
                                .buttonStyle(.borderedProminent)
                                .tint(Color(nsColor: .controlAccentColor))
                        }
                        Button {
                            Task { await store.launchAgentInTerminal("pi") }
                        } label: {
                            Label("Launch Aether Pi", systemImage: "terminal")
                        }
                        .buttonStyle(.bordered)
                    }
                }
                if let safeCap = store.engine?.plannedMaxContext {
                    Divider()
                    HStack(spacing: 24) {
                        inlineFact("Planned Context Cap", value: "\(number(Int(safeCap))) tokens")
                        if let ctx = store.engine?.effectiveContextTokens {
                            inlineFact("Engine Context", value: "\(number(Int(ctx))) tokens")
                        }
                        inlineFact("Network", value: store.health?.bindMode == "lan" ? "LAN (Authenticated)" : "Local Machine Only")
                    }
                }
                ForEach(Array((store.engine?.warnings ?? []).enumerated()), id: \.offset) { _, warning in
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(nsColor: .systemOrange))
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let error = store.engine?.error, !error.isEmpty {
                    Label(error, systemImage: "exclamationmark.octagon.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(nsColor: .systemRed))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(14)
            .flashSurface()

            // Clickable 24h KPI table strip -> jumps to Usage
            Button { store.page = .usage } label: {
                HStack(spacing: 0) {
                    metricCell(
                        label: "Requests (\(store.range))",
                        value: number(store.summary?.requests),
                        detail: store.summary.map { "\($0.errors) errors" } ?? nil
                    )
                    verticalHairline
                    metricCell(
                        label: "Avg Latency",
                        value: latency(store.summary?.averageLatencyMs),
                        detail: store.summary?.averageTtftMs.map { "TTFT \(latency($0))" }
                    )
                    verticalHairline
                    metricCell(
                        label: "Decode Speed",
                        value: speed(store.summary?.decodeTokPerSec),
                        detail: "Streaming only"
                    )
                }
                .fixedSize(horizontal: false, vertical: true)
                .flashTableSurface()
            }
            .buttonStyle(.plain)

            // Quiet Hardware & Environment table strip (no floating cards)
            VStack(alignment: .leading, spacing: 0) {
                sectionHeading("This Mac", trailing: store.hardware?.supported == true ? "COMPATIBLE" : "")
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                hairline
                HStack(alignment: .top, spacing: 0) {
                    VStack(alignment: .leading, spacing: 6) {
                        factRow("Chip & Memory", value: store.hardware.map { "\($0.chipBrand) · \($0.totalMemoryGB) GB" } ?? "Detecting…")
                        factRow("macOS", value: store.hardware?.macosVersion ?? "—")
                        factRow("Splash Track", value: store.health?.engineTrack ?? "—")
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    verticalHairline
                    VStack(alignment: .leading, spacing: 6) {
                        factRow("Router Endpoint", value: store.client.baseURL.absoluteString)
                        factRow("Model Folder", value: store.modelDirectory.isEmpty ? "—" : store.modelDirectory)
                        factRow("Audit Queue", value: store.health.map { "\($0.auditDropped) dropped · \($0.auditLost) unsaved" } ?? "—")
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .flashTableSurface(subtle: true)
        }
    }

    // MARK: - Models (Grouped by Family, Plain-English, Optional Quant Selector)
    private var modelsPage: some View {
        VStack(alignment: .leading, spacing: 18) {
            if store.catalog.isEmpty {
                emptyPanel("Checking compatible models for this Mac…")
            } else {
                let eligible = store.catalog.filter {
                    $0.eligibleOnHost || ($0.ineligibleReason?.contains("unvalidated candidate") == true)
                }
                if eligible.isEmpty {
                    emptyPanel("No DFlash2 model currently fits this Mac’s Splash track and memory tier (\(store.hardware.map { "\($0.totalMemoryGB) GB" } ?? "unknown RAM")).")
                } else {
                    let grouped = groupModelsByFamily(eligible)
                    let recommendedAlias = store.recommendation?.primary?.alias
                        ?? eligible.first(where: { $0.validated == true })?.alias
                        ?? eligible.first?.alias
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(grouped.enumerated()), id: \.element.family) { index, group in
                            let selected = selectedVariant(for: group.family, variants: group.variants)
                            if index > 0 { hairline }
                            modelCard(
                                selected,
                                variants: group.variants,
                                isRecommended: selected.alias == recommendedAlias
                            )
                        }
                    }
                    .flashTableSurface()
                }
            }
            Text("Models are stored in your visible Model Folder (configured in Settings) and never in hidden caches. Every listed model pairs with a DFlash2 draft.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func groupModelsByFamily(_ models: [CatalogModel]) -> [(family: String, variants: [CatalogModel])] {
        var order: [String] = []
        var map: [String: [CatalogModel]] = [:]
        for item in models {
            if map[item.family] == nil { order.append(item.family) }
            map[item.family, default: []].append(item)
        }
        return order.map { ($0, map[$0] ?? []) }
    }

    private func selectedVariant(for family: String, variants: [CatalogModel]) -> CatalogModel {
        if let chosenAlias = selectedVariantByFamily[family],
           let match = variants.first(where: { $0.alias == chosenAlias }) {
            return match
        }
        if let runningModel = store.engine?.model,
           ["starting", "ready", "recovering"].contains(store.engine?.phase ?? ""),
           let running = variants.first(where: { $0.engineId == runningModel }) {
            return running
        }
        // Always default to the #1 recommended Ora quant when no other quant is actively running.
        if let recAlias = store.recommendation?.primary?.alias,
           let recommended = variants.first(where: { $0.alias == recAlias }) {
            return recommended
        }
        if let installed = variants.first(where: { $0.installed == true }) {
            return installed
        }
        if let validated = variants.first(where: { $0.validated == true }) {
            return validated
        }
        return variants[0]
    }

    private func modelCard(_ item: CatalogModel, variants: [CatalogModel], isRecommended: Bool) -> some View {
        let isRunning = store.engine?.model == item.engineId && store.engine?.phase == "ready"
        let isActiveOrStarting = store.engine?.model == item.engineId
            && ["starting", "ready", "recovering"].contains(store.engine?.phase ?? "")
        let isExpanded = expandedModelID == item.family
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 14) {
                Image(systemName: item.installed == true ? "checkmark.circle.fill" : "arrow.down.circle")
                    .font(.system(size: 20))
                    .foregroundStyle(item.installed == true ? Color(nsColor: .systemGreen) : Color.secondary)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(item.family)
                            .font(.system(size: 13.5, weight: .semibold))
                        pill(FlashAppStore.quantLabel(for: item), tint: Color(nsColor: .controlAccentColor))
                        if isRecommended {
                            pill("Recommended", tint: Color(nsColor: .systemOrange))
                        }
                        if item.supportsVision == true {
                            pill("Vision", tint: .secondary)
                        }
                        if store.autoStartModelAlias == item.alias {
                            pill("Auto-start", tint: Color(nsColor: .systemGreen))
                        }
                    }
                    Text(FlashAppStore.plainDescription(for: item))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 12) {
                        if let minRam = item.minimumMemoryForHostGB { Text("Min \(minRam) GB RAM") }
                        if item.alias == "flash__qwen4-35b-a3b-q2kxl" {
                            Text("~26 GiB model files")
                        } else if let w = item.estimatedWeightsGB {
                            Text("~\(w) GiB estimated weights")
                        }
                        if let ctx = item.defaultSafeContext { Text("Safe context \(number(ctx))") }
                        if variants.count > 1 { Text("\(variants.count) quants available") }
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                }

                Spacer(minLength: 8)

                HStack(alignment: .center, spacing: 8) {
                    if item.installed == true && isActiveOrStarting {
                        HStack(spacing: 4) {
                            Text("Auto-start")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                            InfoTipView(
                                text: "Run this model automatically when Aether Flash opens. Only one model can auto-start."
                            )
                            Toggle("", isOn: Binding(
                                get: { store.autoStartModelAlias == item.alias },
                                set: { store.setAutoStartModel(item, enabled: $0) }
                            ))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                        }
                        .padding(.trailing, 4)
                    }

                    Button {
                        expandedModelID = isExpanded ? nil : item.family
                    } label: {
                        Label(isExpanded ? "Hide Details" : "Details", systemImage: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 12))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(variants.count > 1 ? "Select quantization and view technical details" : "Show technical model and draft identifiers")

                    if item.installed == true {
                        if isRunning {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(Color.green)
                                    .frame(width: 6, height: 6)
                                Text("Running")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(Color.green)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Color.green.opacity(0.14), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(Color.green.opacity(0.32), lineWidth: 1)
                            )
                        } else if isActiveOrStarting {
                            HStack(spacing: 5) {
                                ProgressView()
                                    .controlSize(.mini)
                                Text("Starting…")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        } else {
                            Button(role: .destructive) {
                                pendingDeleteModel = item
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 11.5))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(store.modelActionInProgress)
                            .help("Delete \(item.family) (\(FlashAppStore.quantLabel(for: item))) from disk")

                            Button("Run Model") {
                                if let active = store.engine?.model, active != item.engineId,
                                   ["starting", "ready", "recovering"].contains(store.engine?.phase ?? "") {
                                    pendingSwitchModel = item
                                } else {
                                    Task { await store.startModel(item) }
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(Color(nsColor: .controlAccentColor))
                            .controlSize(.small)
                            .disabled(store.modelActionInProgress)
                        }
                    } else if item.installed != true && store.hasModelFeed {
                        if let job = store.downloads[item.alias], job.isActive {
                            Button("Cancel") { Task { await store.cancelDownload(item) } }
                                .disabled(!job.isCancellable)
                        } else {
                            let retry = ["failed", "cancelled"].contains(store.downloads[item.alias]?.phase ?? "")
                            Button(retry ? "Retry Download" : "Download") {
                                Task { await store.downloadModel(item) }
                            }.disabled(store.pendingDownloads.contains(item.alias))
                        }
                    } else {
                        Text(item.installed != true ? "Model feed unavailable" : "Awaiting validation")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let job = store.downloads[item.alias] {
                if job.isActive {
                    if job.totalBytes > 0 {
                        ProgressView(value: Double(min(job.receivedBytes, job.totalBytes)), total: Double(job.totalBytes))
                        Text(job.phase == "installing" ? "Installing model…" : job.phase == "verifying" ? "Verifying files…" : "Downloading model and draft…")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        ProgressView("Checking model files…")
                    }
                } else if job.phase == "failed", let error = job.error {
                    Text(error).font(.caption).foregroundStyle(.secondary)
                }
            }

            if isExpanded {
                Divider()
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(FlashAppStore.plainDescription(for: item))
                            .font(.system(size: 12))
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                        if let perks = item.perks, !perks.isEmpty {
                            HStack(spacing: 6) {
                                ForEach(perks, id: \.self) { perk in
                                    HStack(spacing: 4) {
                                        Image(systemName: "sparkle")
                                            .font(.system(size: 9))
                                            .foregroundStyle(Color(nsColor: .systemOrange))
                                        Text(perk)
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(
                                        Color(nsColor: .controlBackgroundColor),
                                        in: Capsule()
                                    )
                                    .overlay(
                                        Capsule()
                                            .strokeBorder(Color(nsColor: .separatorColor).opacity(0.45), lineWidth: 1)
                                    )
                                }
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Quantization")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            ForEach(variants) { variant in
                                let isSelected = variant.alias == item.alias
                                let isVariantActive = store.engine?.model == variant.engineId
                                    && ["starting", "ready", "recovering"].contains(store.engine?.phase ?? "")
                                HStack(spacing: 8) {
                                    Button {
                                        selectedVariantByFamily[item.family] = variant.alias
                                    } label: {
                                        HStack(spacing: 6) {
                                            if variant.installed == true {
                                                Image(systemName: "checkmark.circle.fill")
                                                    .font(.system(size: 11))
                                                    .foregroundStyle(Color(nsColor: .systemGreen))
                                            }
                                            VStack(alignment: .leading, spacing: 1) {
                                                Text(FlashAppStore.quantLabel(for: variant))
                                                    .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                                                Text("~\(variant.estimatedWeightsGB ?? 0) GB · Min \(variant.minimumMemoryForHostGB ?? 0) GB")
                                                    .font(.system(size: 10))
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(variants.count == 1)

                                    if variant.installed == true {
                                        Divider()
                                            .frame(height: 18)
                                        Button(role: .destructive) {
                                            pendingDeleteModel = variant
                                        } label: {
                                            Image(systemName: "trash")
                                                .font(.system(size: 11))
                                                .foregroundStyle(isVariantActive ? Color.secondary.opacity(0.45) : Color.secondary)
                                        }
                                        .buttonStyle(.plain)
                                        .disabled(isVariantActive || store.modelActionInProgress)
                                        .help(
                                            isVariantActive
                                                ? "Stop \(variant.family) (\(FlashAppStore.quantLabel(for: variant))) before deleting it"
                                                : "Delete \(variant.family) (\(FlashAppStore.quantLabel(for: variant))) from disk"
                                        )
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(
                                    isSelected
                                        ? Color(nsColor: .controlAccentColor).opacity(0.14)
                                        : Color(nsColor: .controlBackgroundColor),
                                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .strokeBorder(
                                            isSelected
                                                ? Color(nsColor: .controlAccentColor).opacity(0.6)
                                                : Color(nsColor: .separatorColor).opacity(0.5),
                                            lineWidth: 1
                                        )
                                )
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        detailRow("Engine ID", value: item.engineId)
                        detailRow("Flash Alias", value: item.alias)
                        if let draft = item.draftRepo { detailRow("DFlash2 Draft", value: draft) }
                        detailRow("Format", value: item.format.uppercased())
                        if let cardURLString = item.modelCardURL,
                           let cardURL = URL(string: cardURLString) {
                            HStack(spacing: 8) {
                                Text("Model Card")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 110, alignment: .leading)
                                Button {
                                    NSWorkspace.shared.open(cardURL)
                                } label: {
                                    Label("Hugging Face Model Card", systemImage: "arrow.up.right.square")
                                        .font(.system(size: 11, weight: .medium))
                                }
                                .buttonStyle(.link)
                                .help(cardURLString)
                            }
                        }
                    }
                    .textSelection(.enabled)
                }
            }
        }
        .padding(13)
    }

    // MARK: - Usage (Column Headers, Readable Numbers, Filter Reset)
    private var usagePage: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let health = store.health, health.auditDropped > 0 || health.auditLost > 0 {
                noticeBanner(BannerNotice(
                    kind: .error,
                    text: "Some usage records are missing since router start: \(health.auditDropped) dropped, \(health.auditLost) unsaved."
                ))
            }
            if store.usageTruncated {
                noticeBanner(BannerNotice(
                    kind: .info,
                    text: "Some breakdown or activity results exceed the display cap. Narrow the time range for full detail."
                ))
            }

            HStack(spacing: 0) {
                metricCell(label: "Requests", value: number(store.summary?.requests), detail: store.summary.map { "\($0.errors) errors" })
                verticalHairline
                metricCell(
                    label: "Prompt / Completion",
                    value: store.summary.map { $0.requests > 0 && $0.knownUsageRequests == 0 ? "— / —" : "\(number($0.promptTokens)) / \(number($0.completionTokens))" } ?? "— / —",
                    detail: store.summary.map { "\($0.knownUsageRequests) of \($0.requests) known" }
                )
                verticalHairline
                metricCell(label: "Avg Latency / TTFT", value: "\(latency(store.summary?.averageLatencyMs)) / \(latency(store.summary?.averageTtftMs))")
                verticalHairline
                metricCell(label: "Decode Speed", value: speed(store.summary?.decodeTokPerSec))
            }
            .fixedSize(horizontal: false, vertical: true)
            .flashTableSurface()

            VStack(alignment: .leading, spacing: 10) {
                sectionHeading("Hourly Activity", trailing: "LATEST 36 ACTIVE HOURS · \(FlashDateFormatter.localTimeZoneAbbreviation.uppercased())")
                if store.series.isEmpty {
                    emptyLine("Activity appears after coding agents send requests through Flash.")
                } else {
                    Chart(Array(store.series.suffix(36))) { row in
                        BarMark(x: .value("Hour", row.key), y: .value("Requests", row.requests))
                            .foregroundStyle(Color(nsColor: .systemOrange))
                            .cornerRadius(3)
                    }
                    .chartLegend(.hidden)
                    .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) }
                    .chartXAxis {
                        AxisMarks(values: .automatic(desiredCount: 6)) { value in
                            AxisGridLine().foregroundStyle(Color(nsColor: .separatorColor).opacity(0.3))
                            AxisValueLabel {
                                if let hour = value.as(String.self) {
                                    Text(FlashDateFormatter.localHourBucket(hour))
                                        .font(.system(size: 10.5, design: .monospaced))
                                }
                            }
                        }
                    }
                    .frame(height: 124)
                    .accessibilityLabel("Hourly Flash request activity")
                    .accessibilityValue("\(store.series.suffix(36).reduce(0) { $0 + $1.requests }) requests in the latest displayed active hours")
                }
            }
            .padding(13)
            .flashTableSurface()

            HStack(alignment: .top, spacing: 0) {
                aggregateTable(title: "By Model", rows: store.byModel, showAll: $showAllModels, formatKey: { store.shortModelName(forEngineId: $0) ?? $0 })
                verticalHairline
                aggregateTable(title: "By Client", rows: store.byClient, showAll: $showAllClients)
            }
            .fixedSize(horizontal: false, vertical: true)
            .flashTableSurface()

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    sectionHeading("Recent Traces", trailing: "")
                    Spacer()
                    TextField("Search request, model, client…", text: $store.search)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 220)
                        .onSubmit { store.traceOffset = 0; Task { await store.refresh(forceAll: true) } }
                    Picker("Status", selection: Binding(
                        get: { store.traceStatus },
                        set: { store.traceStatus = $0; store.traceOffset = 0; Task { await store.refresh(forceAll: true) } }
                    )) {
                        Text("All statuses").tag(""); Text("Successful").tag("ok"); Text("Errors").tag("error")
                    }
                    .pickerStyle(.menu).labelsHidden().frame(width: 130)
                    Button("Filter") { store.traceOffset = 0; Task { await store.refresh(forceAll: true) } }
                        .buttonStyle(.bordered)
                }

                // Explicit column headers
                HStack(spacing: 10) {
                    Spacer().frame(width: 14)
                    Text("Time (\(FlashDateFormatter.localTimeZoneAbbreviation))").frame(width: 138, alignment: .leading)
                    Text("Client").frame(width: 72, alignment: .leading)
                    Text("Task").frame(width: 122, alignment: .leading)
                    Text("Model").frame(maxWidth: .infinity, alignment: .leading)
                    Text("Protocol").frame(width: 80, alignment: .leading)
                    Text("Status").frame(width: 56, alignment: .trailing)
                    Text("Tokens").frame(width: 108, alignment: .trailing)
                }
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.top, 4)
                hairline

                if store.traces.isEmpty {
                    HStack(spacing: 12) {
                        Text("No traces match this range and filter.")
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                        if !store.search.isEmpty || !store.traceStatus.isEmpty {
                            Button("Clear Filters") {
                                store.search = ""
                                store.traceStatus = ""
                                store.traceOffset = 0
                                Task { await store.refresh(forceAll: true) }
                            }
                            .buttonStyle(.link)
                            .font(.system(size: 12))
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 56)
                } else {
                    ForEach(store.traces) { trace in
                        traceRow(trace)
                    }
                }

                HStack {
                    Button("Newer") { store.traceOffset = max(0, store.traceOffset - 10); Task { await store.refresh(forceAll: true) } }
                        .disabled(store.traceOffset == 0)
                    Text(store.traces.isEmpty ? "No rows" : "Rows \(store.traceOffset + 1)–\(store.traceOffset + store.traces.count)")
                        .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                    Button("Older") { store.traceOffset += 10; Task { await store.refresh(forceAll: true) } }
                        .disabled(store.traces.count < 10)
                }
                .padding(.top, 4)
            }
            .padding(16)
            .flashSurface()
        }
    }

    private func resolvedTaskID(for trace: UsageTrace) -> String? {
        if let explicit = trace.taskId, !explicit.isEmpty {
            return explicit
        }
        // Fallback for historical flash-pi traces recorded before x-aether-task-id tagging:
        // match by UTC timestamp window against local delegated tasks.
        guard trace.client == "flash-pi" else { return nil }
        let ts = String(trace.startedAt.prefix(19))
        for task in delegatedTasks.tasks {
            guard let startRaw = task.startedAt ?? task.createdAt else { continue }
            let start = String(startRaw.prefix(19))
            if ts < start { continue }
            if let endRaw = task.finishedAt {
                let end = String(endRaw.prefix(19))
                if ts <= end { return task.id }
            } else if task.isActive {
                return task.id
            }
        }
        return nil
    }

    private func openDelegatedTask(_ taskId: String) {
        delegatedTasks.refresh()
        taskFilter = "all"
        if let idx = delegatedTasks.tasks.firstIndex(where: { $0.id == taskId }) {
            taskPage = idx / 10
        } else {
            taskPage = 0
        }
        expandedTaskID = taskId
        store.agentsTab = .tasks
        store.page = .agents
    }

    private func taskSequenceNumber(for taskId: String) -> Int? {
        guard let idx = delegatedTasks.tasks.firstIndex(where: { $0.id == taskId }) else {
            return nil
        }
        return delegatedTasks.tasks.count - idx
    }

    private func traceRow(_ trace: UsageTrace) -> some View {
        let isError = trace.errorType != nil || (trace.statusCode ?? 200) >= 400
        let expanded = expandedTraceID == trace.id
        let linkedTaskId = resolvedTaskID(for: trace)
        let linkedTaskSeq = linkedTaskId.flatMap { taskSequenceNumber(for: $0) }
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Button {
                    expandedTraceID = expanded ? nil : trace.id
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
                            .frame(width: 14)
                        Text(FlashDateFormatter.localTimestamp(trace.startedAt))
                            .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                            .frame(width: 138, alignment: .leading)
                        Text(trace.client ?? "—")
                            .font(.system(size: 12)).lineLimit(1)
                            .frame(width: 72, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Group {
                    if let tid = linkedTaskId {
                        let fallbackLabel = tid.count > 13 ? String(tid.suffix(11)) : tid
                        let pillLabel = linkedTaskSeq.map { "#\($0)" } ?? fallbackLabel
                        let helpLabel = linkedTaskSeq.map { "Open #\($0) (task-\(tid)) in Agents → Tasks" } ?? "Open task-\(tid) in Agents → Tasks"
                        Button {
                            openDelegatedTask(tid)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "checklist")
                                    .font(.system(size: 9, weight: .semibold))
                                Text(pillLabel)
                                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                    .monospacedDigit()
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color(nsColor: .systemOrange).opacity(0.14), in: Capsule())
                            .foregroundStyle(Color(nsColor: .systemOrange))
                        }
                        .buttonStyle(.plain)
                        .help(helpLabel)
                    } else {
                        Text("—")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.tertiary)
                    }
                }
                .frame(width: 122, alignment: .leading)

                Button {
                    expandedTraceID = expanded ? nil : trace.id
                } label: {
                    HStack(spacing: 10) {
                        HStack(spacing: 6) {
                            Text(store.shortModelName(forEngineId: trace.servedModel ?? trace.requestedModel) ?? "—")
                                .font(.system(size: 11, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                            if let node = trace.servedNode, !node.isEmpty, node != "local" {
                                Text(node)
                                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(Color(nsColor: .systemBlue).opacity(0.16), in: Capsule())
                                    .foregroundStyle(Color(nsColor: .systemBlue))
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Text(trace.protocolName.replacingOccurrences(of: "/v1/", with: ""))
                            .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                            .frame(width: 80, alignment: .leading)
                        pill(trace.statusCode.map(String.init) ?? trace.errorType ?? "—", tint: isError ? Color(nsColor: .systemRed) : Color(nsColor: .systemGreen))
                            .frame(width: 56, alignment: .trailing)
                        Text("\(number(trace.promptTokens)) / \(number(trace.completionTokens))")
                            .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                            .frame(width: 108, alignment: .trailing)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            if expanded {
                let engineName = [trace.engineFamily, trace.engineVersion].compactMap { $0 }.joined(separator: " · ")
                VStack(alignment: .leading, spacing: 6) {
                    detailRow("Request ID", value: trace.requestId)
                    if let tid = linkedTaskId {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text("Task ID")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 80, alignment: .leading)
                            Button {
                                openDelegatedTask(tid)
                            } label: {
                                let detailLabel = linkedTaskSeq.map { "#\($0) · task-\(tid) — Open in Agents → Tasks" } ?? "task-\(tid) — Open in Agents → Tasks"
                                Label(detailLabel, systemImage: "arrow.up.right.square")
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                            }
                            .buttonStyle(.link)
                            .foregroundStyle(Color(nsColor: .systemOrange))
                        }
                    }
                    detailRow("Requested", value: store.shortModelName(forEngineId: trace.requestedModel) ?? "Unknown")
                    detailRow("Served", value: store.shortModelName(forEngineId: trace.servedModel) ?? "Unknown")
                    detailRow("Engine", value: engineName.isEmpty ? "Unknown" : engineName)
                    detailRow("Timing", value: "Latency \(latency(trace.latencyMs.map(Double.init))) · TTFT \(latency(trace.ttftMs.map(Double.init)))")
                    if let error = trace.errorType { detailRow("Error", value: error) }
                }
                .padding(.leading, 24).padding(.top, 10).padding(.bottom, 8)
                .textSelection(.enabled)
            }
        }
        .padding(.vertical, 7)
        .overlay(alignment: .bottom) { hairline }
    }

    // MARK: - Agents (Actionable Pi Launch + Install Status + Working Copy Checkmarks)
    private var agentsPage: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Bundled Aether Pi spotlight card
            HStack(alignment: .center, spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text("Aether Pi").font(.system(size: 14, weight: .semibold))
                        pill("Bundled", tint: Color(nsColor: .systemGreen))
                    }
                    Text("Ready out of the box in an isolated Aether Flash home. Never touches your personal dotfiles or skills.")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    Task { await store.copyAgentCommand("pi") }
                } label: {
                    Label(store.copiedAgent == "pi" ? "Copied" : "Copy Command", systemImage: store.copiedAgent == "pi" ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.bordered)
                .disabled(store.isPreparingCommand)

                Button {
                    Task { await store.launchAgentInTerminal("pi") }
                } label: {
                    Label("Launch Aether Pi", systemImage: "terminal")
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(nsColor: .controlAccentColor))
                .disabled(store.isPreparingCommand)
            }
            .padding(14)
            .flashSurface()

            // External coding tools
            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    sectionHeading("External Coding Tools", trailing: "LOCAL ROUTER")
                    Text("Run your installed coding tools against your active Aether Flash model. Launch one in the built-in terminal or copy the command to run in your own shell.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.bottom, 2)

                ForEach(["codex", "claude", "opencode", "hermes"], id: \.self) { agent in
                    let installed = store.installedExternalAgents[agent] == true
                    let isCopied = store.copiedAgent == agent
                    let displayName = agent == "opencode" ? "OpenCode" : agent.capitalized
                    HStack(spacing: 10) {
                        Text(displayName)
                            .font(.system(size: 13, weight: .medium))
                            .frame(width: 82, alignment: .leading)
                        pill(installed ? "Installed" : "Not installed", tint: installed ? Color(nsColor: .systemGreen) : .secondary)
                        Text("aether-flash \(agent)")
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                        Button {
                            Task { await store.copyAgentCommand(agent) }
                        } label: {
                            Label(isCopied ? "Copied" : "Copy", systemImage: isCopied ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 11.5))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(store.isPreparingCommand)
                        .help("Copy shell command for \(displayName)")

                        Button {
                            Task { await store.launchAgentInTerminal(agent) }
                        } label: {
                            Label("Open Terminal", systemImage: "terminal")
                                .font(.system(size: 11.5))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!installed || store.isPreparingCommand)
                        .help(installed ? "Run \(displayName) inside Aether Flash’s built-in terminal" : "\(displayName) was not found in your PATH")
                    }
                    .padding(.vertical, 5)
                    .overlay(alignment: .bottom) { hairline }
                }

                // Antigravity (agy) integrates via the bundled aether-flash-delegate skill
                let agyInstalled = store.installedExternalAgents["agy"] == true
                HStack(spacing: 10) {
                    Text("Antigravity")
                        .font(.system(size: 13, weight: .medium))
                        .frame(width: 82, alignment: .leading)
                    pill(agyInstalled ? "Installed" : "Not installed", tint: agyInstalled ? Color(nsColor: .systemGreen) : .secondary)
                    Text("agy · delegate skill")
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    pill(
                        store.delegateSkillInstalled ? "Skill Ready" : "Skill Missing",
                        tint: store.delegateSkillInstalled ? Color(nsColor: .systemGreen) : Color(nsColor: .systemOrange)
                    )
                    if !store.delegateSkillInstalled {
                        Button("Install Skill") {
                            store.setAutoInstallDelegateSkill(true)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    } else {
                        Button("Tasks") {
                            store.agentsTab = .tasks
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("View background tasks delegated from Antigravity (agy) and other agents")
                    }
                }
                .padding(.vertical, 5)
            }
            .padding(14)
            .flashSurface()

            Text("Hosted web search is disabled in Flash-launched Codex and Claude. Prompt and response bodies are not stored by default; Pi’s /share and shell tools can access the network outside inference traces.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Embedded wterm Terminal
    private var terminalPage: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(terminal.sessions) { session in
                            terminalTabChip(session)
                        }
                    }
                }
                Spacer(minLength: 8)
                Button {
                    terminal.openShell()
                } label: {
                    Label("New Shell", systemImage: "plus")
                        .font(.system(size: 12))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if let active = terminal.activeSession {
                    Button {
                        active.clearScreen()
                    } label: {
                        Label("Clear", systemImage: "eraser")
                            .font(.system(size: 12))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        active.restart()
                    } label: {
                        Label("Restart", systemImage: "arrow.counterclockwise")
                            .font(.system(size: 12))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Color(nsColor: .controlBackgroundColor))
            .overlay(alignment: .bottom) { hairline }

            if !terminal.sessions.isEmpty {
                ZStack {
                    ForEach(terminal.sessions) { session in
                        let isActive = session.id == terminal.activeSession?.id
                        WTermWebViewRepresentable(session: session)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .opacity(isActive ? 1 : 0)
                            .allowsHitTesting(isActive)
                            .zIndex(isActive ? 1 : 0)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onChange(of: terminal.activeSessionID) { _, _ in
                    terminal.activeSession?.focus()
                }
                .onAppear {
                    terminal.activeSession?.focus()
                }
            } else {
                VStack(spacing: 14) {
                    Image(systemName: "terminal")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(.secondary)
                    Text("No active terminal sessions")
                        .font(.system(size: 15, weight: .semibold))
                    Text("Launch Aether Pi or any installed coding tool from Agents, or open a local shell here.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    HStack(spacing: 10) {
                        Button {
                            Task { await store.launchAgentInTerminal("pi") }
                        } label: {
                            Label("Launch Aether Pi", systemImage: "terminal")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Color(nsColor: .controlAccentColor))
                        .disabled(store.isPreparingCommand)

                        Button {
                            terminal.openShell()
                        } label: {
                            Label("Open Shell", systemImage: "plus")
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(.top, 4)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(32)
            }
        }
    }

    private func terminalTabChip(_ session: TerminalSession) -> some View {
        let isSelected = terminal.activeSession?.id == session.id
        return HStack(spacing: 6) {
            Circle()
                .fill(session.isRunning ? Color(nsColor: .systemGreen) : Color.secondary.opacity(0.5))
                .frame(width: 6, height: 6)
            Text(session.title)
                .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                .lineLimit(1)
            Button {
                terminal.closeSession(session.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Close session")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            isSelected
                ? Color(nsColor: .controlAccentColor).opacity(0.14)
                : Color(nsColor: .windowBackgroundColor).opacity(0.6),
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(isSelected ? 0.7 : 0.4), lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            terminal.activeSessionID = session.id
            session.focus()
        }
    }

    // MARK: - Settings (Compact Native Layout + (i) Hover Tooltips)
    private var settingsPage: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 10) {
                sectionHeading(
                    "Network Access",
                    trailing: "LIVE · NO RESTART",
                    help: store.allowLAN
                        ? "A separate LAN listener is active for authenticated inference (/v1/*). Local coding tools and admin controls remain on the internal loopback port."
                        : "This Mac only. Local coding tools connect automatically on an internally managed loopback port."
                )
                HStack(spacing: 10) {
                    Text("Allow LAN connections")
                        .font(.system(size: 12, weight: .medium))
                    infoTip("Expose authenticated /v1/* inference on your local network so other Macs or LAN tools can connect. Admin controls stay loopback-only.")
                    if store.isTogglingLAN {
                        ProgressView().controlSize(.small)
                    }
                    Spacer()
                    if let lanURL = store.networkStatus?.lanURL {
                        Text(lanURL)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        Button("Copy LAN URL") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(lanURL, forType: .string)
                            store.showNotice(.success, "Copied \(lanURL) to clipboard.", autoDismiss: true)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        Button("Copy Peer Key") {
                            Task { await store.copyPeerKey() }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Copy an inference-scoped API key to pair another Aether Flash Mac with this node (no admin access)")
                    }
                    Toggle("", isOn: Binding(
                        get: { store.allowLAN },
                        set: { enabled in
                            Task {
                                await store.setLanEnabled(enabled)
                                store.syncBonjourAdvertisement()
                            }
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(store.isTogglingLAN)
                }
                Divider()
                HStack(spacing: 8) {
                    Text("Node name")
                        .font(.system(size: 12, weight: .medium))
                    infoTip("Friendly name advertised over Apple Bonjour (_aether-flash._tcp) when Allow LAN connections is enabled.")
                    Spacer()
                    TextField("e.g. studio or sun", text: $store.localNodeNameDraft)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 170)
                    Button("Save") {
                        Task { await store.saveLocalNodeName() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(
                        store.peerActionInProgress
                        || store.localNodeNameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || store.localNodeNameDraft.trimmingCharacters(in: .whitespacesAndNewlines) == (store.peersStatus?.localNodeName ?? "")
                    )
                }
            }
            .padding(14)
            .flashSurface()

            lanPeersSection

            VStack(alignment: .leading, spacing: 10) {
                let cliConfigured = store.zshCLIInstalled || store.bashCLIInstalled
                sectionHeading(
                    "Terminal CLI",
                    trailing: cliConfigured ? "INSTALLED" : "NOT INSTALLED",
                    help: "Adds the `aether-flash` command to ~/.zshrc and ~/.bashrc with zero secrets stored so you can run `aether-flash codex`, `claude`, `hermes`, `opencode`, or `aether-pi` from any terminal. Automatically discovers Flash and warns clearly if Flash is not running."
                )
                HStack(spacing: 10) {
                    Button(cliConfigured ? "Reconfigure Terminal" : "Configure Terminal") {
                        store.installShellCLI(profiles: [.zsh, .bash])
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(nsColor: .controlAccentColor))
                    .controlSize(.small)

                    if cliConfigured {
                        let active = [
                            store.zshCLIInstalled ? "~/.zshrc" : nil,
                            store.bashCLIInstalled ? "~/.bashrc" : nil,
                        ].compactMap { $0 }.joined(separator: " & ")
                        Text(active)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                        infoTip("Configured in \(active) with zero secrets stored. Open a new terminal or run `source ~/.zshrc` to use.")
                    }

                    Spacer()

                    if cliConfigured {
                        Button("Remove", role: .destructive) {
                            store.removeShellCLI(profiles: [.zsh, .bash])
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
            .padding(14)
            .flashSurface()
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        highlightTerminalCLISection ? Color(nsColor: .controlAccentColor) : Color.clear,
                        lineWidth: 2
                    )
                    .animation(.easeInOut(duration: 0.25), value: highlightTerminalCLISection)
            )

            VStack(alignment: .leading, spacing: 10) {
                sectionHeading(
                    "Agent Delegation Skill",
                    trailing: store.delegateSkillInstalled ? "INSTALLED" : "NOT INSTALLED",
                    help: "Lets external coding agents (Antigravity, Codex, Claude Code, Cursor, Hermes, OpenCode) offload background tasks to Aether Flash at $0/token via ~/.agents/skills/aether-flash-delegate."
                )
                settingToggleRow(
                    "Automatically reinstall if missing on launch",
                    help: "Re-creates ~/.agents/skills/aether-flash-delegate on startup if it was removed. Turn off to opt out.",
                    isOn: Binding(
                        get: { store.autoInstallDelegateSkill },
                        set: { store.setAutoInstallDelegateSkill($0) }
                    )
                )
                Divider()
                settingToggleRow(
                    "Allow agents to start & stop the local model",
                    help: "Enabled by default — lets coding agents run `aether-flash start`, `stop`, `restart`, and `status` (via `manage_flash.py`) to wake the model before delegating or free RAM when done.",
                    isOn: Binding(
                        get: { store.allowAgentEngineControl },
                        set: { store.setAllowAgentEngineControl($0) }
                    )
                )
                Divider()
                settingToggleRow(
                    "Save full agent console log (CONSOLE.out)",
                    help: "Captures complete Aether Pi output (stdout & stderr) to CONSOLE.out inside each ~/.local/aether-flash/task-<id>/ folder for full troubleshooting and replay.",
                    isOn: Binding(
                        get: { store.saveAgentConsoleOutput },
                        set: { store.setSaveAgentConsoleOutput($0) }
                    )
                )
            }
            .padding(14)
            .flashSurface()

            VStack(alignment: .leading, spacing: 10) {
                let installedCount = store.catalog.filter { $0.installed == true }.count
                sectionHeading(
                    "Model Storage",
                    trailing: "\(installedCount) INSTALLED",
                    help: "Models live in a visible folder outside ~/.cache/huggingface. Changing this path applies after restarting Flash; existing files are not moved."
                )
                HStack(spacing: 8) {
                    TextField("/Users/you/Aether Flash Models", text: $store.modelDirectory)
                        .textFieldStyle(.roundedBorder)
                    Button("Choose…") { chooseDirectory() }.buttonStyle(.bordered).controlSize(.small)
                    Button("Reveal") {
                        let path = store.modelDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !path.isEmpty {
                            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(store.modelDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .help("Open Model Storage folder in Finder")
                    Button("Clear Models…", role: .destructive) {
                        confirmingClearModels = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(installedCount == 0 || store.modelActionInProgress)
                    .help("Delete all downloaded local models from disk")
                }
            }
            .padding(14)
            .flashSurface()

            VStack(alignment: .leading, spacing: 10) {
                let finishedCount = delegatedTasks.tasks.filter { !$0.isActive }.count
                sectionHeading(
                    "Tasks & Sessions Storage",
                    trailing: "\(delegatedTasks.tasks.count) STORED",
                    help: "Each delegated background task stores its task.md, dod.md, progress.md, result.md, CONSOLE.out, artifacts/, and isolated Aether Pi session here."
                )
                HStack(spacing: 8) {
                    Text(DelegatedTasksStore.tasksRoot.path)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Reveal in Finder") {
                        delegatedTasks.revealTasksRootInFinder()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Button("Clear Tasks…", role: .destructive) {
                        confirmingClearTasks = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(finishedCount == 0)
                    .help("Delete all completed, stopped, and failed task folders (preserves active tasks)")
                }
            }
            .padding(14)
            .flashSurface()

            VStack(alignment: .leading, spacing: 10) {
                sectionHeading(
                    "Runtime Limits",
                    trailing: "APPLIES ON MODEL START",
                    help: "Flash limits the requested context using a memory estimate. Splash checks its own memory plan at startup. Restart the active model after saving for new limits to take effect."
                )
                HStack(alignment: .top, spacing: 18) {
                    VStack(alignment: .leading, spacing: 6) {
                        labeledField("Default context tokens", text: $store.contextLimit, placeholder: "Automatic")
                        HStack(spacing: 6) {
                            ForEach([("Auto", ""), ("80K", "81920"), ("128K", "131072"), ("256K", "262144")], id: \.0) { label, value in
                                let active = store.contextLimit.trimmingCharacters(in: .whitespacesAndNewlines) == value
                                Button(label) {
                                    store.contextLimit = value
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .tint(active ? Color(nsColor: .systemOrange) : nil)
                            }
                        }
                    }
                    labeledField("Concurrent requests (1–64)", text: $store.concurrentRequests, placeholder: "4")
                }
            }
            .padding(14)
            .flashSurface()

            VStack(alignment: .leading, spacing: 10) {
                sectionHeading("Splash Engine & Advanced", trailing: "BUNDLED")
                factRow("Hardware track", value: store.enginePackages?.track ?? store.health?.engineTrack ?? "—")
                factRow("Bundled version", value: store.enginePackages?.bundledVersion ?? "—")
                factRow("Active runtime", value: store.enginePackages?.activeVersion ?? "Bundled runtime")
                if let prev = store.enginePackages?.previousVersion {
                    factRow("Previous version", value: prev)
                }
            }
            .padding(14)
            .flashSurface(subtle: true)
        }
    }

    private var lanPeersSection: some View {
        let paired = store.peersStatus?.peers ?? []
        let mode = store.peersStatus?.routingMode ?? "local_only"
        return VStack(alignment: .leading, spacing: 10) {
            sectionHeading(
                "LAN Peers & Routing",
                trailing: "\(paired.count) PAIRED",
                help: "Discover other Aether Flash Macs on your local network via Apple Bonjour (_aether-flash._tcp) and route coding-agent inference locally, remotely, or across both nodes simultaneously."
            )

            HStack(spacing: 8) {
                Text("Routing mode")
                    .font(.system(size: 12, weight: .medium))
                infoTip("Local Only: this Mac only. Remote Only: send all requests to a paired LAN peer. Both (Balanced): route to whichever healthy node has the fewest active requests. Both (Round Robin): alternate requests across nodes. Individual delegated tasks can override this with --target <name>.")
                Spacer()
                Picker("", selection: Binding(
                    get: { mode },
                    set: { newMode in Task { await store.setRoutingMode(newMode) } }
                )) {
                    Text("Local Only").tag("local_only")
                    Text("Remote Only").tag("remote_only")
                    Text("Both (Balanced)").tag("both_balanced")
                    Text("Both (Round Robin)").tag("both_round_robin")
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(width: 175)
                .disabled(store.peerActionInProgress)
            }

            Divider()

            HStack(spacing: 8) {
                Text("Discovered on LAN")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                infoTip("Macs on the same network with Aether Flash running and Allow LAN connections enabled appear here automatically.")
                Spacer()
                Button("Scan") { bonjour.refreshBrowse() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button("Add by URL…") {
                    peerDraftName = ""
                    peerDraftURL = "http://sun.local:8281"
                    peerDraftKey = ""
                    peerDraftSlots = 4
                    peerConnectError = nil
                    showingConnectPeerSheet = true
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            if bonjour.discoveredPeers.isEmpty {
                Text("No other Aether Flash Macs discovered yet. Enable Allow LAN connections on your second Mac, or click Add by URL…")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(bonjour.discoveredPeers) { peer in
                        let alreadyPaired = paired.contains { $0.url.caseInsensitiveCompare(peer.url) == .orderedSame }
                        HStack(spacing: 8) {
                            Circle()
                                .fill(Color(nsColor: .systemGreen))
                                .frame(width: 7, height: 7)
                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 6) {
                                    Text(peer.nodeName)
                                        .font(.system(size: 12, weight: .semibold))
                                    if let model = peer.model {
                                        Text(model)
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                    if let slots = peer.slots {
                                        Text("\(slots) slots")
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                                Text(peer.url)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(.tertiary)
                            }
                            Spacer()
                            Button(alreadyPaired ? "Update…" : "Connect…") {
                                peerDraftName = peer.nodeName.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
                                peerDraftURL = peer.url
                                peerDraftKey = ""
                                peerDraftSlots = peer.slots ?? 4
                                peerConnectError = nil
                                showingConnectPeerSheet = true
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        .padding(.vertical, 3)
                    }
                }
            }

            if !paired.isEmpty {
                Divider()
                Text("Paired Peers")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(paired) { peer in
                        HStack(spacing: 8) {
                            Circle()
                                .fill(peer.healthy ? Color(nsColor: .systemGreen) : Color(nsColor: .systemRed))
                                .frame(width: 7, height: 7)
                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 6) {
                                    Text(peer.name)
                                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    Text(peer.model ?? (peer.healthy ? "Idle" : "Offline"))
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(peer.healthy ? .secondary : Color(nsColor: .systemRed))
                                    Text("\(peer.inFlight)/\(peer.slots) active")
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(.tertiary)
                                }
                                Text(peer.lastError ?? peer.url)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer()
                            Button(role: .destructive) {
                                Task { await store.removePeer(name: peer.name) }
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 11))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(store.peerActionInProgress)
                            .help("Remove paired peer \(peer.name)")
                        }
                        .padding(.vertical, 3)
                    }
                }
            }
        }
        .padding(14)
        .flashSurface()
        .onAppear { bonjour.startBrowsing() }
    }

    private var connectPeerSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Connect LAN Aether Flash Peer")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
            }
            VStack(alignment: .leading, spacing: 10) {
                labeledField("Peer Alias (used in --target <name>)", text: $peerDraftName, placeholder: "e.g. sun, studio, node2")
                labeledField("Peer URL", text: $peerDraftURL, placeholder: "http://sun.local:8281")
                VStack(alignment: .leading, spacing: 4) {
                    Text("Peer Key (click Copy Peer Key on the remote Mac)")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    SecureField("sk-flash-…", text: $peerDraftKey)
                        .textFieldStyle(.roundedBorder)
                }
            }
            if let err = peerConnectError {
                Text(err)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color(nsColor: .systemRed))
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Cancel") { showingConnectPeerSheet = false }
                    .buttonStyle(.bordered)
                Spacer()
                if peerConnecting {
                    ProgressView().controlSize(.small)
                }
                Button("Test & Connect") {
                    peerConnectError = nil
                    peerConnecting = true
                    let name = peerDraftName.trimmingCharacters(in: .whitespacesAndNewlines)
                    let url = peerDraftURL.trimmingCharacters(in: .whitespacesAndNewlines)
                    let key = peerDraftKey.trimmingCharacters(in: .whitespacesAndNewlines)
                    let slots = peerDraftSlots
                    Task {
                        let err = await store.connectPeer(name: name, url: url, apiKey: key, slots: slots)
                        peerConnecting = false
                        if let err {
                            peerConnectError = err
                        } else {
                            showingConnectPeerSheet = false
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(nsColor: .controlAccentColor))
                .disabled(
                    peerConnecting
                    || peerDraftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || peerDraftURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || peerDraftKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
            }
        }
        .padding(18)
        .frame(width: 440)
    }

    private var settingsSaveBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "pencil.circle.fill")
                .foregroundStyle(Color(nsColor: .systemOrange))
            Text("You have unsaved settings changes.")
                .font(.system(size: 12, weight: .medium))
            Spacer()
            Button("Discard") { store.resetSettingsDrafts() }
                .buttonStyle(.bordered)
            Button("Save Settings") { Task { await store.saveSettings() } }
                .buttonStyle(.borderedProminent)
                .tint(Color(nsColor: .controlAccentColor))
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
        .background(Color(nsColor: .controlBackgroundColor))
        .overlay(alignment: .top) { hairline }
    }

    private func startModelToLaunchSheet(agent: String) -> some View {
        let agentName = FlashAppStore.agentDisplayName(agent)
        let readyModel = store.preferredModelToStart
        let downloadModel = store.preferredModelToDownload
        return VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color(nsColor: .systemOrange).opacity(0.16))
                        .frame(width: 42, height: 42)
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(Color(nsColor: .systemOrange))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(readyModel != nil ? "Start a model to launch \(agentName)" : "Download a model to launch \(agentName)")
                        .font(.system(size: 15, weight: .semibold))
                    Text(readyModel != nil
                         ? "No local model is currently running. Start one right here and \(agentName) will open automatically."
                         : "You need at least one installed DFlash2 model before launching \(agentName).")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let model = readyModel {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Color(nsColor: .systemGreen))
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(model.family)
                                .font(.system(size: 13, weight: .semibold))
                            pill(FlashAppStore.quantLabel(for: model), tint: Color(nsColor: .controlAccentColor))
                        }
                        Text(FlashAppStore.plainDescription(for: model))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer()
                }
                .padding(12)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color(nsColor: .systemOrange).opacity(0.45), lineWidth: 1))

                if store.isStartingForLaunch {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Starting \(model.family) (\(FlashAppStore.quantLabel(for: model)))… \(agentName) will launch automatically when ready.")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }

                HStack {
                    Button("Choose Another Model") {
                        store.pendingLaunchAgent = nil
                        store.page = .models
                    }
                    .buttonStyle(.bordered)
                    .disabled(store.isStartingForLaunch)
                    Spacer()
                    Button("Cancel") {
                        store.pendingLaunchAgent = nil
                    }
                    .buttonStyle(.bordered)
                    .disabled(store.isStartingForLaunch)
                    Button {
                        Task { await store.startModelAndLaunch(model: model, agent: agent) }
                    } label: {
                        Label(store.isStartingForLaunch ? "Starting…" : "Start Model & Launch \(agentName)", systemImage: "bolt.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(nsColor: .controlAccentColor))
                    .disabled(store.isStartingForLaunch)
                }
            } else {
                HStack {
                    Button("Cancel") {
                        store.pendingLaunchAgent = nil
                    }
                    .buttonStyle(.bordered)
                    Spacer()
                    Button("Open Models") {
                        store.pendingLaunchAgent = nil
                        store.page = .models
                    }
                    .buttonStyle(.bordered)
                    if let rec = downloadModel, store.hasModelFeed {
                        Button {
                            store.pendingLaunchAgent = nil
                            store.page = .models
                            Task { await store.downloadModel(rec) }
                        } label: {
                            Label("Download \(rec.family) (\(FlashAppStore.quantLabel(for: rec)))", systemImage: "arrow.down.circle")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Color(nsColor: .controlAccentColor))
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 470)
    }

    private func firstRunDownloadSheet(model: CatalogModel) -> some View {
        let quant = FlashAppStore.quantLabel(for: model)
        let hostText: String = {
            if let hw = store.hardware {
                return "\(hw.chipBrand) · \(hw.totalMemoryGB) GB"
            }
            return "Apple Silicon"
        }()
        let ctxText: String = {
            let ctx = model.defaultSafeContext ?? model.maxNativeContext ?? 81_920
            return "\(ctx / 1024)K ctx"
        }()
        let sizeText: String = {
            if model.alias.contains("ora-35bpw") { return "~27 GB" }
            if model.alias.contains("ora-26bpw") { return "~24 GB" }
            if let gb = model.estimatedWeightsGB { return "~\(gb) GB" }
            return "Local GGUF"
        }()

        return VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                if let icon = NSApp.applicationIconImage {
                    Image(nsImage: icon)
                        .resizable()
                        .frame(width: 44, height: 44)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color(nsColor: .systemOrange).opacity(0.16))
                            .frame(width: 44, height: 44)
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(Color(nsColor: .systemOrange))
                    }
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text("Welcome to Aether Flash")
                        .font(.system(size: 16, weight: .semibold))
                    Text("Download our recommended Qwen4 Ora model to start running local coding agents right away.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text(model.family)
                            .font(.system(size: 13.5, weight: .semibold))
                        pill("Recommended", tint: Color(nsColor: .systemOrange))
                        pill(quant, tint: Color(nsColor: .controlAccentColor))
                        Spacer()
                    }
                    Text(model.shortDescription ?? "Top-tested Qwen4 Ora model tuned for fast local agentic coding on Apple Silicon.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)

                hairline

                HStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("YOUR MAC")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text(hostText)
                            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)

                    verticalHairline

                    VStack(alignment: .leading, spacing: 2) {
                        Text("DOWNLOAD")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text(sizeText)
                            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    }
                    .frame(width: 96, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)

                    verticalHairline

                    VStack(alignment: .leading, spacing: 2) {
                        Text("CONTEXT")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text(ctxText)
                            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    }
                    .frame(width: 96, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                }
            }
            .flashTableSurface()

            HStack {
                Button("Not Now") {
                    store.showFirstRunDownloadSheet = false
                    store.markFirstRunOnboardingSeen()
                }
                .buttonStyle(.bordered)
                Button("Browse Models") {
                    store.showFirstRunDownloadSheet = false
                    store.markFirstRunOnboardingSeen()
                    store.page = .models
                }
                .buttonStyle(.bordered)
                Spacer()
                Button {
                    store.showFirstRunDownloadSheet = false
                    store.markFirstRunOnboardingSeen()
                    store.page = .models
                    Task { await store.downloadModel(model) }
                } label: {
                    Label("Download \(model.family)", systemImage: "arrow.down.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(nsColor: .controlAccentColor))
            }
        }
        .padding(20)
        .frame(width: 490)
    }

    private var quickStartCheatsheetSheet: some View {
        let cliInstalled = store.zshCLIInstalled || store.bashCLIInstalled
        return VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                if let icon = NSApp.applicationIconImage {
                    Image(nsImage: icon)
                        .resizable()
                        .frame(width: 38, height: 38)
                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Aether Flash Quick-Start Cheatsheet")
                        .font(.system(size: 15.5, weight: .semibold))
                    Text("Two ways to work with your local Apple Silicon model — no per-token fees.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            HStack(alignment: .top, spacing: 0) {
                // Mode 01: Standalone
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 6) {
                        Text("01 · STANDALONE")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(Color(nsColor: .systemGreen))
                        Spacer()
                        pill("No Per-Token Fees", tint: Color(nsColor: .systemGreen))
                    }
                    Text("Local Coding Agent")
                        .font(.system(size: 14, weight: .semibold))
                    Text("Use built-in Aether Pi in Agents → Terminal, or run your existing CLI agents on Flash’s shared local engine:")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    VStack(alignment: .leading, spacing: 5) {
                        cheatsheetCodeRow("aether-flash aether-pi", note: "built-in agent")
                        cheatsheetCodeRow("aether-flash codex", note: "Codex CLI")
                        cheatsheetCodeRow("aether-flash claude", note: "Claude Code")
                        cheatsheetCodeRow("aether-flash hermes", note: "Hermes Agent")
                        cheatsheetCodeRow("aether-flash opencode", note: "OpenCode")
                    }
                    .padding(9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

                    HStack(spacing: 6) {
                        Text(cliInstalled
                             ? "Requires one-time setup in Settings → Terminal CLI (configured)."
                             : "Requires one-time setup in Settings → Terminal CLI.")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Button("Settings →") {
                            openTerminalCLISettings()
                        }
                        .buttonStyle(.link)
                        .font(.system(size: 10.5, weight: .medium))
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .topLeading)

                verticalHairline

                // Mode 02: Background Teammate
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 6) {
                        Text("02 · TEAMMATE")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(Color(nsColor: .systemOrange))
                        Spacer()
                        pill("Maximize Paid Plans", tint: Color(nsColor: .systemOrange))
                    }
                    Text("Support for Cloud Agents")
                        .font(.system(size: 14, weight: .semibold))
                    Text("In Antigravity (agy), Claude Code, Codex, Cursor, OpenCode, or Hermes, just ask in plain English:")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    VStack(alignment: .leading, spacing: 6) {
                        cheatsheetPromptRow("“Ask Aether Flash to write unit tests for src/auth/.”")
                        cheatsheetPromptRow("“Tell Aether Flash to explore src/api/ in read-only mode.”")
                        cheatsheetPromptRow("“Check my Aether Flash tasks.”")
                        cheatsheetPromptRow("“Stop all running Aether Flash tasks.”")
                    }
                    .padding(9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

                    Text("Best results: delegate short, reachable slices (1–5 files), verify, then delegate the next. Track live progress in the menu bar (⚡ 1) and Agents → Tasks.")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .fixedSize(horizontal: false, vertical: true)
            .flashTableSurface()

            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(cliInstalled ? Color(nsColor: .systemGreen) : Color(nsColor: .systemOrange))
                        .frame(width: 7, height: 7)
                    Text(cliInstalled ? "Terminal CLI installed" : "Terminal CLI not installed yet")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                if !cliInstalled {
                    Button("Configure Terminal") {
                        store.installShellCLI(profiles: [.zsh, .bash])
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(nsColor: .controlAccentColor))
                    .controlSize(.small)
                }
                Spacer()
                Button("Done") {
                    showingQuickStartCheatsheet = false
                }
                .buttonStyle(.bordered)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 680)
    }

    private func openTerminalCLISettings() {
        showingQuickStartCheatsheet = false
        store.page = .settings
        highlightTerminalCLISection = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3.5))
            highlightTerminalCLISection = false
        }
    }

    private func cheatsheetCodeRow(_ cmd: String, note: String) -> some View {
        HStack(spacing: 6) {
            Text("$ \(cmd)")
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(Color(nsColor: .systemOrange))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 4)
            Text(note)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private func cheatsheetPromptRow(_ prompt: String) -> some View {
        HStack(alignment: .top, spacing: 5) {
            Text("›")
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(Color(nsColor: .systemOrange))
            Text(prompt)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Shared Helpers
    private var statusColor: Color {
        switch store.engine?.phase {
        case "ready": Color(nsColor: .systemGreen)
        case "starting", "recovering", "stopping": Color(nsColor: .systemOrange)
        case "failed": Color(nsColor: .systemRed)
        default: Color.secondary
        }
    }
    private var statusLabel: String { store.engine?.phase.capitalized ?? "Connecting" }
    private var hairline: some View { Rectangle().fill(Color(nsColor: .separatorColor).opacity(0.5)).frame(height: 1) }

    private func pill(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(tint.opacity(0.12), in: Capsule())
            .foregroundStyle(tint)
    }

    private var verticalHairline: some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor).opacity(0.55))
            .frame(width: 1)
    }

    private func metricCell(label: String, value: String, detail: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label.uppercased())
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .tracking(0.6)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(value)
                .font(.system(size: 19, weight: .semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            if let detail {
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func infoTip(_ text: String) -> some View {
        InfoTipView(text: text)
    }

    private func settingToggleRow(_ title: String, help: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
            infoTip(help)
            Spacer()
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }

    private func sectionHeading(_ title: String, trailing: String, help: String? = nil) -> some View {
        HStack(spacing: 6) {
            Text(title).font(.system(size: 13, weight: .semibold))
            if let help {
                infoTip(help)
            }
            Spacer()
            if !trailing.isEmpty {
                Text(trailing)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private func inlineFact(_ label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.system(size: 11)).foregroundStyle(.secondary)
            Text(value).font(.system(size: 12, weight: .medium, design: .monospaced))
        }
    }

    private func factRow(_ label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).font(.system(size: 12)).foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Text(value).font(.system(size: 12, design: .monospaced))
                .multilineTextAlignment(.trailing).lineLimit(1).truncationMode(.middle)
                .textSelection(.enabled)
        }
    }

    private func detailRow(_ label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                .frame(width: 96, alignment: .leading)
            Text(value).font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func emptyLine(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .center)
    }

    private func emptyPanel(_ text: String) -> some View {
        Label(text, systemImage: "memorychip")
            .font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 84, alignment: .leading)
            .padding(.horizontal, 18)
            .flashSurface()
    }

    private func aggregateTable(
        title: String,
        rows: [UsageAggregate],
        showAll: Binding<Bool>,
        formatKey: ((String) -> String)? = nil
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeading(title, trailing: "ROLLUP")
            if rows.isEmpty { emptyLine("No data in this range.") }
            ForEach(showAll.wrappedValue ? rows : Array(rows.prefix(8))) { row in
                let label = row.key.isEmpty ? "Unknown" : (formatKey?(row.key) ?? row.key)
                HStack(spacing: 10) {
                    Text(label)
                        .font(.system(size: 12, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Text("\(number(row.requests)) req").font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                    Text(speed(row.decodeTokPerSec)).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                }
                .padding(.vertical, 5)
                .overlay(alignment: .bottom) { hairline }
            }
            if rows.count > 8 {
                Button(showAll.wrappedValue ? "Show less" : "Show all \(rows.count)") {
                    showAll.wrappedValue.toggle()
                }.buttonStyle(.link).font(.system(size: 12))
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func labeledField(_ title: String, text: Binding<String>, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(size: 12, weight: .medium))
            TextField(placeholder, text: text).textFieldStyle(.roundedBorder).frame(maxWidth: 240)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Use This Folder"
        if panel.runModal() == .OK, let url = panel.url { store.modelDirectory = url.path }
    }

    private func exportTraces() async {
        do {
            let data = try await store.client.exportTraces(range: store.range)
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "aether-flash-traces-\(store.range).ndjson"
            guard panel.runModal() == .OK, let url = panel.url else { return }
            try data.write(to: url, options: .atomic)
            store.showNotice(.success, "Exported \(data.split(separator: 10).count) trace records.", autoDismiss: true)
        } catch {
            store.showNotice(.error, error.localizedDescription)
        }
    }

    private func number(_ value: Int?) -> String {
        guard let value else { return "—" }
        return value.formatted(.number)
    }
    private func latency(_ value: Double?) -> String {
        guard let value else { return "—" }
        return value < 1000 ? "\(Int(value.rounded())) ms" : String(format: "%.1f s", value / 1000)
    }
    private func speed(_ value: Double?) -> String {
        guard let value, value > 0 else { return "—" }
        return String(format: "%.1f tok/s", value)
    }
}

private struct InfoTipView: View {
    let text: String
    @State private var isHovering = false
    @State private var isPresented = false
    @State private var hoverTask: Task<Void, Never>?

    var body: some View {
        Button {
            hoverTask?.cancel()
            isPresented.toggle()
        } label: {
            Image(systemName: isHovering || isPresented ? "info.circle.fill" : "info.circle")
                .font(.system(size: 11.5))
                .foregroundStyle(isHovering || isPresented ? .secondary : .tertiary)
                .frame(width: 18, height: 18)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovering = hovering
            hoverTask?.cancel()
            if hovering {
                hoverTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 140_000_000)
                    guard !Task.isCancelled, isHovering else { return }
                    isPresented = true
                }
            } else {
                hoverTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 180_000_000)
                    guard !Task.isCancelled, !isHovering else { return }
                    isPresented = false
                }
            }
        }
        .popover(isPresented: $isPresented, arrowEdge: .top) {
            Text(text)
                .font(.system(size: 11.5))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 290, alignment: .leading)
                .padding(10)
        }
    }
}

private enum FlashDateFormatter {
    static var localTimeZoneAbbreviation: String {
        TimeZone.current.abbreviation() ?? "Local"
    }

    static func parseUTC(_ raw: String) -> Date? {
        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = isoFrac.date(from: raw) { return date }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: raw) { return date }

        let fallback = DateFormatter()
        fallback.locale = Locale(identifier: "en_US_POSIX")
        fallback.timeZone = TimeZone(secondsFromGMT: 0)
        fallback.dateFormat = "yyyy-MM-dd HH:mm:ss"
        if let date = fallback.date(from: String(raw.prefix(19)).replacingOccurrences(of: "T", with: " ")) {
            return date
        }
        return nil
    }

    static func localTimestamp(_ raw: String) -> String {
        guard let date = parseUTC(raw) else {
            return String(raw.prefix(19)).replacingOccurrences(of: "T", with: " ")
        }
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = .current
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return fmt.string(from: date)
    }

    static func localHourBucket(_ raw: String) -> String {
        guard let date = parseUTC(raw) else {
            return String(raw.dropFirst(5).prefix(11)).replacingOccurrences(of: "T", with: " ")
        }
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = .current
        fmt.dateFormat = "MM-dd HH:mm"
        return fmt.string(from: date)
    }

    private static let embeddedUTCRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|\+00:00)"#
    )

    /// Rewrites any embedded ISO-8601 UTC timestamps (e.g. in progress.md / result.md)
    /// into the Mac's local timezone so collapsed rows and expanded details always agree.
    static func localizeEmbeddedUTCTimestamps(_ text: String) -> String {
        guard let regex = embeddedUTCRegex else { return text }
        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        guard !matches.isEmpty else { return text }
        let mutable = NSMutableString(string: text)
        for match in matches.reversed() {
            let raw = nsText.substring(with: match.range)
            mutable.replaceCharacters(in: match.range, with: localTimestamp(raw))
        }
        return mutable as String
    }
}

private extension View {
    func flashSurface(subtle: Bool = false) -> some View {
        flashTableSurface(subtle: subtle)
    }

    func flashTableSurface(subtle: Bool = false) -> some View {
        background(
            Rectangle()
                .fill(subtle ? Color(nsColor: .controlBackgroundColor).opacity(0.45) : Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            Rectangle()
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.55), lineWidth: 1)
                .allowsHitTesting(false)
        )
    }
}
