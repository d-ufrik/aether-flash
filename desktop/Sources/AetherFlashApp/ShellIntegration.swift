import Foundation

/// Manages resilient, marker-delimited `aether-flash` CLI shell integration in `~/.zshrc` and `~/.bashrc`.
/// Zero shell startup overhead (defines a function only) and zero hardcoded secrets or ports.
enum ShellProfile: String, CaseIterable, Identifiable {
    case zsh = ".zshrc"
    case bash = ".bashrc"

    var id: String { rawValue }
    var displayName: String { "~\(rawValue == ".zshrc" ? "/.zshrc" : "/.bashrc")" }
    var fileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(rawValue)
    }
}

enum ShellIntegration {
    static let startMarker = "# >>> aether-flash cli >>>"
    static let endMarker = "# <<< aether-flash cli <<<"

    static let snippet: String = """
    \(startMarker)
    aether-flash() {
      local bin=""
      if [ -x "/Applications/Aether Flash.app/Contents/MacOS/aether-flash" ]; then
        bin="/Applications/Aether Flash.app/Contents/MacOS/aether-flash"
      elif [ -x "$HOME/Applications/Aether Flash.app/Contents/MacOS/aether-flash" ]; then
        bin="$HOME/Applications/Aether Flash.app/Contents/MacOS/aether-flash"
      else
        echo "Aether Flash.app was not found in /Applications or ~/Applications." >&2
        echo "Reinstall Aether Flash or remove the '\(startMarker)' block from your shell profile." >&2
        return 1
      fi
      "$bin" "$@"
    }
    \(endMarker)
    """

    static func isInstalled(in profile: ShellProfile) -> Bool {
        guard let content = try? String(contentsOf: profile.fileURL, encoding: .utf8) else {
            return false
        }
        return content.contains(startMarker) && content.contains(endMarker)
    }

    static var isInstalledAnywhere: Bool {
        ShellProfile.allCases.contains { isInstalled(in: $0) }
    }

    static func install(in profiles: [ShellProfile]) throws {
        for profile in profiles {
            let url = profile.fileURL
            let existing = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            let cleaned = stripBlock(from: existing)
            let separator = cleaned.isEmpty ? "" : (cleaned.hasSuffix("\n") ? "\n" : "\n\n")
            let updated = cleaned + separator + snippet + "\n"
            try updated.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    static func uninstall(from profiles: [ShellProfile]) throws {
        for profile in profiles {
            let url = profile.fileURL
            guard let existing = try? String(contentsOf: url, encoding: .utf8),
                  existing.contains(startMarker) else {
                continue
            }
            let cleaned = stripBlock(from: existing)
            let updated = cleaned.isEmpty ? "" : (cleaned.hasSuffix("\n") ? cleaned : cleaned + "\n")
            try updated.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    static func stripBlock(from content: String) -> String {
        let lines = content.components(separatedBy: "\n")
        var result: [String] = []
        var skipping = false
        for line in lines {
            if line.trimmingCharacters(in: .whitespaces) == startMarker {
                skipping = true
                continue
            }
            if skipping {
                if line.trimmingCharacters(in: .whitespaces) == endMarker {
                    skipping = false
                }
                continue
            }
            result.append(line)
        }
        // Trim trailing extra blank lines left by removal.
        while result.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            result.removeLast()
        }
        return result.joined(separator: "\n")
    }
}
