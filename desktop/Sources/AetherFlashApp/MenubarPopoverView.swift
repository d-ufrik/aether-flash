import AppKit
import Darwin
import SwiftUI

/// Lightweight macOS host memory sampler (active + wired + compressed vs physical RAM).
/// Only runs while the menu bar popover is visible — zero background or hot-path cost.
@MainActor
final class HostMemorySampler: ObservableObject {
    @Published var usedGB: Double = 0
    @Published var totalGB: Double = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824.0
    @Published var ratio: Double = 0

    private var timer: Task<Void, Never>?

    func start() {
        sampleOnce()
        timer?.cancel()
        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { break }
                self?.sampleOnce()
            }
        }
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    func sampleOnce() {
        let totalBytes = Double(ProcessInfo.processInfo.physicalMemory)
        guard totalBytes > 0 else { return }

        var vmStats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &vmStats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return }

        let pageSize = Double(vm_kernel_page_size)
        let active = Double(vmStats.active_count) * pageSize
        let wired = Double(vmStats.wire_count) * pageSize
        let compressed = Double(vmStats.compressor_page_count) * pageSize
        let usedBytes = min(totalBytes, max(0, active + wired + compressed))

        self.totalGB = totalBytes / 1_073_741_824.0
        self.usedGB = usedBytes / 1_073_741_824.0
        self.ratio = min(1.0, max(0.0, usedBytes / totalBytes))
    }
}

struct MenubarPopoverView: View {
    @ObservedObject var store: FlashAppStore
    @ObservedObject var delegatedTasks: DelegatedTasksStore
    @ObservedObject var memory: HostMemorySampler
    let updateAvailable: Bool
    let onOpenFlash: () -> Void
    let onOpenModels: () -> Void
    let onOpenTasks: () -> Void
    let onLaunchPi: () -> Void
    let onCheckForUpdates: () -> Void
    let onQuit: () -> Void
    let onDismiss: () -> Void

    private var phase: String {
        store.engine?.phase ?? (store.health == nil ? "offline" : "stopped")
    }

    private var isRunningOrStarting: Bool {
        ["starting", "ready", "recovering"].contains(phase)
    }

    private var canStart: Bool {
        ["stopped", "failed"].contains(phase) && !store.modelActionInProgress && store.preferredStartModel != nil
    }

    private var canStop: Bool {
        isRunningOrStarting && !store.modelActionInProgress
    }

    private var canRestart: Bool {
        ["ready", "failed"].contains(phase) && !store.modelActionInProgress && store.preferredStartModel != nil
    }

    private var statusColor: Color {
        switch phase {
        case "ready": return .green
        case "starting", "recovering", "stopping": return .orange
        case "failed", "offline": return .red
        default: return .secondary
        }
    }

    private var statusLabel: String {
        switch phase {
        case "ready": return "Ready"
        case "starting": return "Starting"
        case "recovering": return "Recovering"
        case "stopping": return "Stopping"
        case "failed": return "Error"
        case "offline": return "Offline"
        default: return "Stopped"
        }
    }

    private var ramBarColor: Color {
        if memory.ratio >= 0.85 { return .red }
        if memory.ratio >= 0.70 { return .orange }
        return .green
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerSection

            if let err = store.engine?.error, !err.isEmpty {
                alertStrip(err, color: .red)
            } else if let h = store.health, h.auditDropped > 0 || h.auditLost > 0 {
                alertStrip("Usage incomplete: \(h.auditDropped) dropped, \(h.auditLost) unsaved", color: .orange)
            }

            // 1. Topmost primary action
            Button(action: {
                onDismiss()
                onOpenFlash()
            }) {
                HStack(spacing: 8) {
                    Image(systemName: "macwindow")
                        .font(.system(size: 13, weight: .semibold))
                    Text("Open Aether Flash…")
                        .font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Text("⌘D")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.75))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color(nsColor: .controlAccentColor))
                )
            }
            .buttonStyle(.plain)

            // 2. Active model lifecycle controls
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    controlButton(
                        title: "Start",
                        symbol: "play.fill",
                        enabled: canStart
                    ) {
                        Task { await store.startPreferredModel() }
                    }
                    controlButton(
                        title: "Stop",
                        symbol: "stop.fill",
                        enabled: canStop
                    ) {
                        Task { await store.stopModel() }
                    }
                    controlButton(
                        title: "Restart",
                        symbol: "arrow.clockwise",
                        enabled: canRestart
                    ) {
                        Task { await store.restartActiveModel() }
                    }
                }

                menuActionRow(
                    title: "Go to Models…",
                    symbol: "cube.box",
                    shortcut: "⌘M"
                ) {
                    onDismiss()
                    onOpenModels()
                }

                menuActionRow(
                    title: "Launch Aether Pi",
                    symbol: "terminal",
                    shortcut: "⌘P"
                ) {
                    onDismiss()
                    onLaunchPi()
                }

                if let summary = delegatedTasks.popoverTaskSummary {
                    menuActionRow(
                        title: "Delegated Tasks: \(summary)",
                        symbol: "checklist",
                        shortcut: nil,
                        badgeDot: true
                    ) {
                        onDismiss()
                        onOpenTasks()
                    }
                }
            }

            Divider()

            // 3. Telemetry card (RAM bar + Tokens + tok/s)
            telemetryCard

            Divider()

            // 4. Updates & Quit
            VStack(spacing: 2) {
                menuActionRow(
                    title: updateAvailable ? "Update Available…" : "Check for Updates…",
                    symbol: "arrow.down.circle",
                    shortcut: nil,
                    badgeDot: updateAvailable
                ) {
                    onDismiss()
                    onCheckForUpdates()
                }

                menuActionRow(
                    title: "Quit Aether Flash",
                    symbol: "power",
                    shortcut: "⌘Q"
                ) {
                    onQuit()
                }
            }
        }
        .padding(12)
        .frame(width: 316)
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "bolt.fill")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.orange)
                Text("Aether Flash")
                    .font(.system(size: 13.5, weight: .semibold))
                if let version = store.displayVersion {
                    Text("v\(version)")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(
                            Capsule(style: .continuous)
                                .fill(Color.primary.opacity(0.07))
                        )
                }
                Spacer()
                HStack(spacing: 5) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 7, height: 7)
                    Text(statusLabel)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    Capsule(style: .continuous)
                        .fill(statusColor.opacity(0.12))
                )
            }

            HStack(spacing: 5) {
                Image(systemName: "cpu")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                if let shortName = store.activeShortModelName {
                    Text(shortName)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else {
                    Text("No model running")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var telemetryCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            // RAM Usage Bar
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline) {
                    HStack(spacing: 4) {
                        Image(systemName: "memorychip")
                            .font(.system(size: 10, weight: .semibold))
                        Text("RAM")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(.secondary)
                    Spacer()
                    Text(String(format: "%.1f / %.0f GB", memory.usedGB, memory.totalGB))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Text("\(Int((memory.ratio * 100).rounded()))%")
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(ramBarColor)
                }

                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule(style: .continuous)
                            .fill(Color.primary.opacity(0.10))
                        Capsule(style: .continuous)
                            .fill(ramBarColor)
                            .frame(width: max(4, geo.size.width * memory.ratio))
                    }
                }
                .frame(height: 6)
            }

            // Tokens & Speed (24h summary from Splash streaming logs/traces)
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Tokens (24h)")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text(formattedTokens)
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(alignment: .trailing, spacing: 2) {
                    Text("Speed")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text(formattedSpeed)
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(store.summary?.decodeTokPerSec != nil ? .primary : .secondary)
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.05))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                )
        )
    }

    private var formattedTokens: String {
        guard let s = store.summary else { return "—" }
        let totalIn = s.promptTokens
        let totalOut = s.completionTokens
        if totalIn == 0 && totalOut == 0 { return "0" }
        return "\(compactCount(totalIn)) in · \(compactCount(totalOut)) out"
    }

    private var formattedSpeed: String {
        guard let tps = store.summary?.decodeTokPerSec, tps > 0 else { return "—" }
        return String(format: "%.1f tok/s", tps)
    }

    private func compactCount(_ value: Int) -> String {
        if value >= 1_000_000 {
            return String(format: "%.1fM", Double(value) / 1_000_000.0)
        }
        if value >= 1_000 {
            return String(format: "%.1fK", Double(value) / 1_000.0)
        }
        return "\(value)"
    }

    private func alertStrip(_ text: String, color: Color) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(color)
            Text(text)
                .font(.system(size: 11))
                .lineLimit(2)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(color.opacity(0.12))
        )
    }

    private func controlButton(
        title: String,
        symbol: String,
        enabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 10.5, weight: .semibold))
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(enabled ? 0.08 : 0.03))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.primary.opacity(enabled ? 0.12 : 0.05), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1.0 : 0.45)
    }

    private func menuActionRow(
        title: String,
        symbol: String,
        shortcut: String?,
        badgeDot: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        MenubarHoverRow(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(width: 16, alignment: .center)
                Text(title)
                    .font(.system(size: 12.5))
                if badgeDot {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 6, height: 6)
                }
                Spacer()
                if let shortcut {
                    Text(shortcut)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
    }
}

private struct MenubarHoverRow<Content: View>: View {
    let action: () -> Void
    @ViewBuilder let content: () -> Content
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isHovering ? Color.primary.opacity(0.09) : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}
