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

    /// Called on app launch: installs the skill if missing and the user has not opted out.
    static func ensureInstalledIfEnabled() {
        guard autoInstallEnabled, !isInstalled else { return }
        do {
            try install()
            NSLog("DelegateSkillManager: installed aether-flash-delegate into %@", installDir.path)
        } catch {
            NSLog("DelegateSkillManager: auto-install skipped/failed: %@", error.localizedDescription)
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

        let scriptsDir = installDir.appendingPathComponent("scripts", isDirectory: true)
        if let items = try? fm.contentsOfDirectory(at: scriptsDir, includingPropertiesForKeys: nil) {
            for item in items where item.pathExtension == "py" {
                try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: item.path)
            }
        }
    }
}
