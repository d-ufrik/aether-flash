// DelegatedTasksStore — watches ~/.local/aether-flash/task-*/meta.json for background tasks
// delegated to Aether Flash (Aether Pi) by external coding agents (Codex, Claude Code,
// Hermes, OpenCode, Cursor, Antigravity).

import AppKit
import Darwin
import Foundation

struct DelegatedTask: Identifiable, Equatable {
    let id: String
    let title: String
    let caller: String
    let status: String
    let readOnly: Bool
    let cwd: String
    let taskDir: URL
    let model: String?
    let createdAt: String?
    let startedAt: String?
    let finishedAt: String?
    let pid: Int32?
    let exitCode: Int?
    let error: String?
    let hasResult: Bool
    let artifactNames: [String]

    var isActive: Bool {
        status == "running" || status == "queued"
    }

    var progressText: String {
        let p = taskDir.appendingPathComponent("progress.md")
        return (try? String(contentsOf: p, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    var resultText: String {
        let p = taskDir.appendingPathComponent("result.md")
        return (try? String(contentsOf: p, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}

@MainActor
final class DelegatedTasksStore: ObservableObject {
    @Published private(set) var tasks: [DelegatedTask] = []

    private var timer: Task<Void, Never>?

    static var tasksRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/aether-flash", isDirectory: true)
    }

    var runningTasks: [DelegatedTask] {
        tasks.filter(\.isActive)
    }

    /// Ultra-compact menu bar badge: ONLY the count (1..9, or 9+ if >9).
    /// Returns nil when no delegated tasks are currently active.
    var menuBarCountBadge: String? {
        let count = runningTasks.count
        guard count > 0 else { return nil }
        return count > 9 ? " 9+" : " \(count)"
    }

    /// Detailed summary shown when the menu bar icon is clicked (count + calling coding agent(s)).
    var popoverTaskSummary: String? {
        let active = runningTasks
        guard !active.isEmpty else { return nil }
        var seen: [String] = []
        for task in active {
            let name = task.caller.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = name.isEmpty ? "agent" : name
            if !seen.contains(label) {
                seen.append(label)
            }
        }
        let callers = seen.prefix(2).joined(separator: ", ") + (seen.count > 2 ? " +\(seen.count - 2)" : "")
        let countLabel = active.count > 9 ? "9+" : "\(active.count)"
        return "\(countLabel) · \(callers)"
    }

    func startPolling() {
        refresh()
        timer?.cancel()
        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { break }
                self?.refresh()
            }
        }
    }

    func stopPolling() {
        timer?.cancel()
        timer = nil
    }

    func refresh() {
        let fm = FileManager.default
        let root = Self.tasksRoot
        guard let entries = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            if !tasks.isEmpty { tasks = [] }
            return
        }

        let taskDirs = entries
            .filter { $0.lastPathComponent.hasPrefix("task-") }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }

        var loaded: [DelegatedTask] = []
        for dir in taskDirs.prefix(100) {
            let metaURL = dir.appendingPathComponent("meta.json")
            guard let data = try? Data(contentsOf: metaURL),
                  let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { continue }

            let taskId = (raw["task_id"] as? String)
                ?? String(dir.lastPathComponent.dropFirst("task-".count))
            let title = (raw["title"] as? String) ?? "Delegated task"
            let caller = (raw["caller"] as? String) ?? "agent"
            var status = (raw["status"] as? String) ?? "unknown"
            let readOnly = (raw["read_only"] as? Bool) ?? false
            let cwd = (raw["cwd"] as? String) ?? ""
            let model = raw["model"] as? String
            let createdAt = raw["created_at"] as? String
            let startedAt = raw["started_at"] as? String
            let finishedAt = raw["finished_at"] as? String
            let pid = (raw["pid"] as? NSNumber)?.int32Value
            let exitCode = (raw["exit_code"] as? NSNumber)?.intValue
            let error = raw["error"] as? String

            let resultURL = dir.appendingPathComponent("result.md")
            let resultSize = (try? fm.attributesOfItem(atPath: resultURL.path)[.size] as? NSNumber)?.intValue ?? 0
            let hasResult = resultSize > 0

            // Reconcile stale running/queued tasks if PID has already exited.
            if (status == "running" || status == "queued"), let pid, !Self.pidAlive(pid) {
                status = hasResult ? "completed" : "failed"
            }

            let artifactsDir = dir.appendingPathComponent("artifacts", isDirectory: true)
            let artifactNames = ((try? fm.contentsOfDirectory(atPath: artifactsDir.path)) ?? [])
                .filter { !$0.hasPrefix(".") }
                .sorted()

            loaded.append(DelegatedTask(
                id: taskId,
                title: title,
                caller: caller,
                status: status,
                readOnly: readOnly,
                cwd: cwd,
                taskDir: dir,
                model: model,
                createdAt: createdAt,
                startedAt: startedAt,
                finishedAt: finishedAt,
                pid: pid,
                exitCode: exitCode,
                error: error,
                hasResult: hasResult,
                artifactNames: artifactNames
            ))
        }

        if loaded != tasks {
            tasks = loaded
        }
    }

    func stopTask(_ task: DelegatedTask) {
        if let pid = task.pid, pid > 0 {
            let pgid = getpgid(pid)
            if pgid > 0 {
                _ = Darwin.kill(-pgid, SIGTERM)
            } else {
                _ = Darwin.kill(pid, SIGTERM)
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2.0) {
                if Self.pidAlive(pid) {
                    if pgid > 0 {
                        _ = Darwin.kill(-pgid, SIGKILL)
                    } else {
                        _ = Darwin.kill(pid, SIGKILL)
                    }
                }
            }
        }
        markStopped(taskDir: task.taskDir)
        refresh()
    }

    func stopAllRunning() {
        for task in runningTasks {
            stopTask(task)
        }
    }

    func openInFinder(_ task: DelegatedTask) {
        NSWorkspace.shared.activateFileViewerSelecting([task.taskDir])
    }

    func revealTasksRootInFinder() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: Self.tasksRoot.path) {
            try? fm.createDirectory(at: Self.tasksRoot, withIntermediateDirectories: true)
        }
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: Self.tasksRoot.path)
    }

    /// Removes a single finished/stopped/failed delegated task folder. Refuses while active.
    @discardableResult
    func deleteTask(_ task: DelegatedTask) -> Bool {
        guard !task.isActive else { return false }
        do {
            try FileManager.default.removeItem(at: task.taskDir)
            refresh()
            return true
        } catch {
            return false
        }
    }

    /// Removes all finished/stopped/failed delegated task folders, preserving any active/running tasks.
    @discardableResult
    func clearFinishedTasks() -> Int {
        let fm = FileManager.default
        var removed = 0
        for task in tasks where !task.isActive {
            do {
                try fm.removeItem(at: task.taskDir)
                removed += 1
            } catch {
                // Best-effort per directory
            }
        }
        refresh()
        return removed
    }

    private func markStopped(taskDir: URL) {
        let metaURL = taskDir.appendingPathComponent("meta.json")
        guard let data = try? Data(contentsOf: metaURL),
              var raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return }
        raw["status"] = "stopped"
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime]
        raw["finished_at"] = fmt.string(from: Date())
        if let updated = try? JSONSerialization.data(withJSONObject: raw, options: [.prettyPrinted]) {
            try? updated.write(to: metaURL, options: .atomic)
        }
    }

    private nonisolated static func pidAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if Darwin.kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }
}
