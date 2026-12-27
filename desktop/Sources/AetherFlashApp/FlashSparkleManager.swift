// FlashSparkleManager — wraps Sparkle 2's SPUStandardUpdaterController for Aether Flash.
//
// Mirrors Aether Desktop's SparkleManager design:
// - Primary feed: Cloudflare R2 appcast at https://flash-models.deivid.ws/app/macos/appcast.xml
// - Fallback feed: optional GitHub Releases latest appcast (if configured in Info.plist)
// - Safe failure-modal policy: if SUPublicEDKey is missing or placeholder (dev builds),
//   Sparkle stays inert so no intrusive modal fires on launch; manual "Check for Updates…"
//   posts a non-blocking macOS notification instead.

import AppKit
import Sparkle
import UserNotifications

private final class FlashSparkleDelegate: NSObject, SPUUpdaterDelegate {
    var onUpdateFound: ((SUAppcastItem) -> Void)?

    static let primaryAppcastURL = "https://flash-models.deivid.ws/app/macos/appcast.xml"

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        DispatchQueue.main.async { [weak self] in self?.onUpdateFound?(item) }
    }

    func feedURLString(for updater: SPUUpdater) -> String? {
        if let infoURL = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String {
            let trimmed = infoURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, Self.isReachable(trimmed) {
                return trimmed
            }
        }
        if Self.isReachable(Self.primaryAppcastURL) {
            return Self.primaryAppcastURL
        }
        if let fallback = Bundle.main.object(forInfoDictionaryKey: "AetherFlashFallbackFeedURL") as? String {
            let trimmed = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                NSLog("FlashSparkle: primary appcast unreachable — using fallback feed")
                return trimmed
            }
        }
        return Self.primaryAppcastURL
    }

    private static func isReachable(_ urlString: String, timeout: TimeInterval = 3) -> Bool {
        guard let url = URL(string: urlString) else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        req.timeoutInterval = timeout
        let sem = DispatchSemaphore(value: 0)
        var reachable = false
        let task = URLSession.shared.dataTask(with: req) { _, resp, err in
            if err == nil, let http = resp as? HTTPURLResponse, (200..<400).contains(http.statusCode) {
                reachable = true
            }
            sem.signal()
        }
        task.resume()
        _ = sem.wait(timeout: .now() + timeout + 1)
        return reachable
    }
}

final class FlashSparkleManager: NSObject {
    let isConfigured: Bool
    private let updaterController: SPUStandardUpdaterController?
    private let delegateProxy: FlashSparkleDelegate?

    var onUpdateFound: ((SUAppcastItem) -> Void)? {
        get { delegateProxy?.onUpdateFound }
        set { delegateProxy?.onUpdateFound = newValue }
    }

    init(startBackgroundChecks: Bool) {
        let edKey = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String
        let trimmed = edKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let placeholders = ["", "@SPARKLE_PUBLIC_ED_KEY@"]
        let configured = !placeholders.contains(trimmed)

        self.isConfigured = configured
        if configured {
            let proxy = FlashSparkleDelegate()
            self.delegateProxy = proxy
            let controller = SPUStandardUpdaterController(
                startingUpdater: startBackgroundChecks,
                updaterDelegate: proxy,
                userDriverDelegate: nil
            )
            // Check for new versions at least every 1 hour (3600s, Sparkle 2 minimum).
            controller.updater.automaticallyChecksForUpdates = true
            controller.updater.updateCheckInterval = 3600
            self.updaterController = controller
        } else {
            self.delegateProxy = nil
            self.updaterController = nil
            NSLog("FlashSparkle: SUPublicEDKey is not configured; auto-update is disabled for this build")
        }

        super.init()
    }

    @objc func checkForUpdates(_ sender: Any?) {
        guard let controller = updaterController else {
            notifyFailure(
                title: "Updates not configured yet",
                body: "This build does not have a Sparkle signing key embedded. Rebuild with a Sparkle Ed25519 key to enable in-app updates."
            )
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        controller.checkForUpdates(sender)
    }

    private func notifyFailure(title: String, body: String) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            let request = UNNotificationRequest(
                identifier: "ai.aether.flash.sparkle.\(UUID().uuidString)",
                content: content,
                trigger: nil
            )
            center.add(request, withCompletionHandler: nil)
        }
    }
}
