// DelegateSkillManager — manages ~/.agents/skills/aether-flash-delegate for external coding agents.
//
// By default (opt-out in Settings), Aether Flash checks on launch whether the
// general delegation skill is installed in ~/.agents/skills/aether-flash-delegate
// and installs it from the bundled app resources if missing.

import Foundation

enum DelegateSkillManager {
    static let autoInstallKey = "ai.aether.flash.autoInstallDelegateSkill"

    static var installDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".agents/skills/aether-flash-delegate", isDirectory: true)
    }

    static var autoInstallEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: autoInstallKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: autoInstallKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: autoInstallKey)
        }
    }

    static var isInstalled: Bool {
        let fm = FileManager.default
        let skill = installDir.appendingPathComponent("SKILL.md").path
        let runner = installDir.appendingPathComponent("scripts/delegate_task.py").path
        return fm.fileExists(atPath: skill) && fm.fileExists(atPath: runner)
    }

    static func bundledSourceDir() -> URL? {
        guard let res = Bundle.main.resourceURL else { return nil }
        let candidate = res.appendingPathComponent("skills/aether-flash-delegate", isDirectory: true)
        let skill = candidate.appendingPathComponent("SKILL.md").path
        return FileManager.default.fileExists(atPath: skill) ? candidate : nil
    }

    static let agentSkillParentDirs: [String] = [
        ".codex/skills",
        ".claude/skills",
        ".gemini/antigravity/skills",
        ".hermes/skills",
        ".config/opencode/skills",
        ".cursor/skills",
    ]

    static var versionFileURL: URL {
        installDir.appendingPathComponent(".skill-version")
    }

    static var bundledAppVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "0.0.0"
    }

    static var installedSkillVersion: String? {
        try? String(contentsOf: versionFileURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static var needsUpgrade: Bool {
        guard isInstalled else { return true }
        guard bundledSourceDir() != nil else { return false }
        let current = installedSkillVersion
        return current == nil || current != bundledAppVersion
    }

    /// Called on app launch: installs or upgrades the skill when bundled version changes,
    /// unless the user has opted out in Settings.
    static func ensureInstalledIfEnabled() {
        guard autoInstallEnabled else { return }
        if needsUpgrade {
            do {
                try install()
                NSLog("DelegateSkillManager: installed/upgraded aether-flash-delegate (%@) into %@", bundledAppVersion, installDir.path)
            } catch {
                NSLog("DelegateSkillManager: auto-install skipped/failed: %@", error.localizedDescription)
            }
        } else {
            linkIntoInstalledAgents()
        }
    }

    static func install() throws {
        guard let src = bundledSourceDir() else {
            throw NSError(
                domain: "ai.aether.flash.delegate-skill",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Bundled aether-flash-delegate skill not found in Aether Flash.app."]
            )
        }
        let fm = FileManager.default
        let parent = installDir.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        if fm.fileExists(atPath: installDir.path) {
            try fm.removeItem(at: installDir)
        }
        try fm.copyItem(at: src, to: installDir)
        try? (bundledAppVersion + "\n").write(to: versionFileURL, atomically: true, encoding: .utf8)

        let scriptsDir = installDir.appendingPathComponent("scripts", isDirectory: true)
        if let items = try? fm.contentsOfDirectory(at: scriptsDir, includingPropertiesForKeys: nil) {
            for item in items where item.pathExtension == "py" {
                try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: item.path)
            }
        }
        linkIntoInstalledAgents()
    }

    /// Symlink ~/.agents/skills/aether-flash-delegate into any existing agent skill directories
    /// (Antigravity/agy, Codex, Claude Code, Hermes, OpenCode, Cursor) so every installed agent discovers it.
    static func linkIntoInstalledAgents() {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        for rel in agentSkillParentDirs {
            let parent = home.appendingPathComponent(rel, isDirectory: true)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: parent.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let linkURL = parent.appendingPathComponent("aether-flash-delegate")
            if fm.fileExists(atPath: linkURL.path) { continue }
            try? fm.createSymbolicLink(at: linkURL, withDestinationURL: installDir)
        }
    }
}
