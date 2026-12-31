// FlashBonjourManager — native macOS Apple Bonjour (_aether-flash._tcp.) ZeroConf
// discovery and advertisement for pairing Aether Flash Macs on the same LAN.
// TXT records carry ONLY non-sensitive metadata (never API keys or tokens).

import Foundation

struct DiscoveredFlashPeer: Identifiable, Equatable {
    let id: String
    let serviceName: String
    let nodeName: String
    let host: String
    let port: Int
    let version: String?
    let model: String?
    let contextLength: Int?
    let slots: Int?

    var url: String {
        let cleanHost = host.hasSuffix(".") ? String(host.dropLast()) : host
        return "http://\(cleanHost):\(port)"
    }
}

@MainActor
final class FlashBonjourManager: NSObject, ObservableObject {
    static let serviceType = "_aether-flash._tcp."
    static let domain = "local."

    @Published var discoveredPeers: [DiscoveredFlashPeer] = []
    @Published var isBrowsing: Bool = false
    @Published var isAdvertising: Bool = false

    let localNodeID: String
    private var advertiser: NetService?
    private var browser: NetServiceBrowser?
    private var resolvingServices: [NetService] = []
    private var resolvedByKey: [String: DiscoveredFlashPeer] = [:]

    override init() {
        let defaultsKey = "aetherFlashLocalNodeUUID"
        if let existing = UserDefaults.standard.string(forKey: defaultsKey), !existing.isEmpty {
            self.localNodeID = existing
        } else {
            let fresh = UUID().uuidString.lowercased()
            UserDefaults.standard.set(fresh, forKey: defaultsKey)
            self.localNodeID = fresh
        }
        super.init()
    }

    /// Advertise this Mac on Bonjour ONLY when Allow LAN connections is ON.
    func updateAdvertisement(
        lanEnabled: Bool,
        port: Int,
        nodeName: String,
        version: String,
        model: String?,
        contextLength: Int?,
        slots: Int
    ) {
        guard lanEnabled, port > 0 else {
            stopAdvertising()
            return
        }

        let cleanName = nodeName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (Host.current().localizedName ?? "Aether Flash")
            : nodeName.trimmingCharacters(in: .whitespacesAndNewlines)

        var txt: [String: Data] = [
            "id": Data(localNodeID.utf8),
            "name": Data(cleanName.utf8),
            "v": Data(version.utf8),
            "slots": Data(String(max(1, slots)).utf8),
        ]
        if let model, !model.isEmpty {
            txt["model"] = Data(model.utf8)
        }
        if let contextLength, contextLength > 0 {
            txt["ctx"] = Data(String(contextLength).utf8)
        }
        let txtData = NetService.data(fromTXTRecord: txt)

        if let existing = advertiser, existing.port == port, existing.name == cleanName {
            existing.setTXTRecord(txtData)
            return
        }

        stopAdvertising()
        let svc = NetService(domain: Self.domain, type: Self.serviceType, name: cleanName, port: Int32(port))
        svc.delegate = self
        svc.setTXTRecord(txtData)
        svc.publish()
        advertiser = svc
        isAdvertising = true
    }

    func stopAdvertising() {
        advertiser?.stop()
        advertiser = nil
        isAdvertising = false
    }

    func startBrowsing() {
        if browser != nil { return }
        let b = NetServiceBrowser()
        b.delegate = self
        b.searchForServices(ofType: Self.serviceType, inDomain: Self.domain)
        browser = b
        isBrowsing = true
    }

    func refreshBrowse() {
        stopBrowsing()
        resolvedByKey.removeAll()
        discoveredPeers = []
        startBrowsing()
    }

    func stopBrowsing() {
        browser?.stop()
        browser = nil
        resolvingServices.forEach { $0.stop() }
        resolvingServices.removeAll()
        isBrowsing = false
    }

    private func rebuildList() {
        discoveredPeers = resolvedByKey.values.sorted {
            $0.nodeName.localizedCaseInsensitiveCompare($1.nodeName) == .orderedAscending
        }
    }
}

extension FlashBonjourManager: NetServiceBrowserDelegate {
    nonisolated func netServiceBrowser(
        _ browser: NetServiceBrowser,
        didFind service: NetService,
        moreComing: Bool
    ) {
        Task { @MainActor in
            service.delegate = self
            resolvingServices.append(service)
            service.resolve(withTimeout: 5.0)
        }
    }

    nonisolated func netServiceBrowser(
        _ browser: NetServiceBrowser,
        didRemove service: NetService,
        moreComing: Bool
    ) {
        Task { @MainActor in
            let key = "\(service.name)|\(service.domain)"
            resolvedByKey.removeValue(forKey: key)
            resolvingServices.removeAll { $0 === service }
            rebuildList()
        }
    }
}

extension FlashBonjourManager: NetServiceDelegate {
    nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
        let host = sender.hostName ?? ""
        let port = sender.port
        let name = sender.name
        let domain = sender.domain
        let rawTXT = sender.txtRecordData()

        Task { @MainActor in
            guard !host.isEmpty, port > 0 else { return }
            let dict = rawTXT.map { NetService.dictionary(fromTXTRecord: $0) } ?? [:]
            func txtString(_ k: String) -> String? {
                guard let d = dict[k], let s = String(data: d, encoding: .utf8), !s.isEmpty else { return nil }
                return s
            }
            let peerID = txtString("id") ?? "\(host):\(port)"
            if peerID == localNodeID {
                return // Ignore self-advertisement
            }
            let peer = DiscoveredFlashPeer(
                id: peerID,
                serviceName: name,
                nodeName: txtString("name") ?? name,
                host: host,
                port: port,
                version: txtString("v"),
                model: txtString("model"),
                contextLength: txtString("ctx").flatMap(Int.init),
                slots: txtString("slots").flatMap(Int.init)
            )
            resolvedByKey["\(name)|\(domain)"] = peer
            rebuildList()
        }
    }
}
