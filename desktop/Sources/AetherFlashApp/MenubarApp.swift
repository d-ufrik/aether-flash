import AppKit
import Combine
import Darwin
import Foundation
import SwiftUI

@MainActor
final class MenubarApp: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private static let reopenNotification = Notification.Name("ai.aether.flash.reopenWindow")

    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private let memorySampler = HostMemorySampler()
    private let router = RouterProcess()
    private var client: FlashClient!
    private var store: FlashAppStore?
    private var dashboard: FlashWindow?
    private var sparkle: FlashSparkleManager?
    private var updateAvailable = false
    private var cancellables: Set<AnyCancellable> = []
    private var instanceLockFD: Int32 = -1
    private var globalClickMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        try? router.ensureDirectories()
        guard acquireSingleInstanceLock() else {
            DistributedNotificationCenter.default().postNotificationName(
                Self.reopenNotification,
                object: router.supportDir.path,
                userInfo: nil,
                deliverImmediately: true
            )
            if let bundleID = Bundle.main.bundleIdentifier {
                let myPID = ProcessInfo.processInfo.processIdentifier
                for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleID) where app.processIdentifier != myPID {
                    app.activate(options: [.activateAllWindows])
                }
            }
            NSApp.terminate(nil)
            return
        }

        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleReopenNotification),
            name: Self.reopenNotification,
            object: router.supportDir.path
        )

        installStandardMainMenu()
        NSApp.setActivationPolicy(.regular)
        if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let iconImage = NSImage(contentsOf: iconURL) {
            NSApp.applicationIconImage = iconImage
            NSApp.dockTile.display()
        }
        DelegateSkillManager.ensureInstalledIfEnabled()

        let adminKey = router.ensureAdminKey()
        _ = router.ensurePiKeyFile()
        router.startIfNeeded()
        client = FlashClient(bindAddress: router.localBindAddress ?? router.bindAddress, apiKey: adminKey)
        let appStore = FlashAppStore(client: client, router: router)
        appStore.onLaunchPi = { [weak self] in self?.launchPiInFlash() }
        self.store = appStore
        let win = FlashWindow(store: appStore)
        self.dashboard = win

        let sparkleMgr = FlashSparkleManager(startBackgroundChecks: true)
        sparkleMgr.onUpdateFound = { [weak self] _ in
            Task { @MainActor in
                self?.updateAvailable = true
                self?.refreshPopoverContent()
            }
        }
        self.sparkle = sparkleMgr

        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.target = self
            button.action = #selector(togglePopover(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        self.statusItem = item
        updateIcon(phase: "starting", auditWarning: false)

        appStore.$engine
            .combineLatest(appStore.$health, appStore.delegatedTasks.$tasks)
            .receive(on: RunLoop.main)
            .sink { [weak self] engine, health, _ in
                let auditWarning = (health?.auditDropped ?? 0) > 0 || (health?.auditLost ?? 0) > 0
                self?.updateIcon(
                    phase: engine?.phase ?? "stopped",
                    auditWarning: auditWarning,
                    taskBadge: appStore.delegatedTasks.menuBarCountBadge,
                    taskSummary: appStore.delegatedTasks.popoverTaskSummary
                )
            }
            .store(in: &cancellables)

        appStore.startPolling()
        appStore.delegatedTasks.startPolling()
        win.show()
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopGlobalClickMonitor()
        memorySampler.stop()
        DistributedNotificationCenter.default().removeObserver(self)
        store?.terminal.terminateAll()
        store?.stopPolling()
        store?.delegatedTasks.stopPolling()
        router.stop()
        if instanceLockFD >= 0 {
            Darwin.close(instanceLockFD)
            instanceLockFD = -1
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        dashboard?.show()
        return true
    }

    @objc private func handleReopenNotification() {
        dashboard?.show()
    }

    private static let canonicalBundleID = "ai.aether.flash"

    private func acquireSingleInstanceLock() -> Bool {
        let myPID = ProcessInfo.processInfo.processIdentifier
        let bundleID = Bundle.main.bundleIdentifier ?? Self.canonicalBundleID
        let matchingApps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            + (bundleID == Self.canonicalBundleID ? [] : NSRunningApplication.runningApplications(withBundleIdentifier: Self.canonicalBundleID))
        let hasOtherBundleInstance = matchingApps.contains { $0.processIdentifier != myPID && !$0.isTerminated }
        if hasOtherBundleInstance && ProcessInfo.processInfo.environment["AETHER_FLASH_DATA_DIR"] == nil {
            return false
        }

        let lockPath = router.supportDir.appendingPathComponent("app.lock").path
        let fd = Darwin.open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC | O_EXLOCK | O_NONBLOCK, 0o600)
        if fd < 0 {
            return errno != EWOULDBLOCK && errno != EAGAIN
        }
        _ = Darwin.ftruncate(fd, 0)
        let pidStr = "\(myPID)\n"
        _ = pidStr.withCString { Darwin.write(fd, $0, strlen($0)) }
        instanceLockFD = fd
        return true
    }

    private func installStandardMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: "Aether Flash")
        let checkUpdates = NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "")
        checkUpdates.target = self
        appMenu.addItem(checkUpdates)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Aether Flash", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
    }

    private func updateIcon(phase: String, auditWarning: Bool, taskBadge: String? = nil, taskSummary: String? = nil) {
        guard let button = statusItem?.button else { return }
        let effectivePhase = auditWarning ? "failed" : phase
        let symbolName: String
        let label: String
        switch effectivePhase {
        case "ready":
            symbolName = "bolt.fill"
            label = "Aether Flash: Ready"
        case "starting", "recovering":
            symbolName = "bolt.badge.clock"
            label = effectivePhase == "recovering" ? "Aether Flash: Recovering" : "Aether Flash: Starting"
        case "stopping":
            symbolName = "bolt.badge.clock"
            label = "Aether Flash: Stopping"
        case "failed":
            symbolName = "exclamationmark.triangle.fill"
            label = "Aether Flash: Attention needed"
        default:
            symbolName = "bolt"
            label = "Aether Flash: Stopped"
        }
        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: label)
        image?.isTemplate = true
        button.image = image
        button.imagePosition = .imageLeading
        if let taskBadge, !taskBadge.isEmpty {
            button.attributedTitle = NSAttributedString(
                string: taskBadge,
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
                ]
            )
            let detail = taskSummary ?? taskBadge.trimmingCharacters(in: .whitespaces)
            button.toolTip = "\(label) · Delegated: \(detail)"
            button.setAccessibilityLabel("\(label), delegated tasks: \(detail)")
        } else {
            button.title = ""
            button.toolTip = label
            button.setAccessibilityLabel(label)
        }
        button.setAccessibilityHelp("Open Aether Flash status and model controls")
    }

    @objc private func togglePopover(_ sender: Any?) {
        if popover.isShown {
            closePopover()
            return
        }
        guard let button = statusItem?.button else { return }
        refreshPopoverContent()
        memorySampler.start()
        if let store {
            Task { await store.refresh(forceAll: true) }
        }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
        startGlobalClickMonitor()
    }

    private func refreshPopoverContent() {
        guard let store else { return }
        let view = MenubarPopoverView(
            store: store,
            delegatedTasks: store.delegatedTasks,
            memory: memorySampler,
            updateAvailable: updateAvailable,
            onOpenFlash: { [weak self] in self?.openDashboard() },
            onOpenModels: { [weak self] in self?.openModels() },
            onOpenTasks: { [weak self] in self?.openTasks() },
            onLaunchPi: { [weak self] in self?.launchPiInFlash() },
            onCheckForUpdates: { [weak self] in self?.checkForUpdates() },
            onQuit: { [weak self] in self?.quitApp() },
            onDismiss: { [weak self] in self?.closePopover() }
        )
        let host = NSHostingController(rootView: view)
        host.sizingOptions = [.preferredContentSize]
        popover.contentViewController = host
    }

    private func closePopover() {
        popover.performClose(nil)
        memorySampler.stop()
        stopGlobalClickMonitor()
    }

    func popoverDidClose(_ notification: Notification) {
        memorySampler.stop()
        stopGlobalClickMonitor()
    }

    private func startGlobalClickMonitor() {
        stopGlobalClickMonitor()
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in
                if self?.popover.isShown == true {
                    self?.closePopover()
                }
            }
        }
    }

    private func stopGlobalClickMonitor() {
        if let monitor = globalClickMonitor {
            NSEvent.removeMonitor(monitor)
            globalClickMonitor = nil
        }
    }

    @objc private func openDashboard() { dashboard?.show() }
    @objc private func openModels() { dashboard?.showModels() }
    @objc private func openTasks() { dashboard?.showTasks() }

    @objc private func launchPiInFlash() {
        dashboard?.showAgents(terminal: store?.engine?.phase == "ready")
        guard let store else { return }
        Task { await store.launchAgentInTerminal("pi") }
    }

    @objc private func checkForUpdates() {
        sparkle?.checkForUpdates(nil)
    }

    @objc private func quitApp() {
        closePopover()
        DispatchQueue.main.async {
            NSApp.terminate(nil)
        }
    }
}
