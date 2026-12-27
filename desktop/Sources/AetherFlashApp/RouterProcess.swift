import Foundation
import Darwin

/// Supervises the Flash-owned `aether-flash-router` binary with isolated paths
/// and distinct ports (`127.0.0.1:8281` default) so it never collides with
/// Aether Desktop (`8181`) or Aether X (`8080`).
final class RouterProcess {
    static func validateBind(_ value: String, allowLAN: Bool) -> Bool {
        let host: String
        let port: String
        if value.hasPrefix("[") {
            guard let close = value.firstIndex(of: "]"), value.index(after: close) < value.endIndex,
                  value[value.index(after: close)] == ":" else { return false }
            host = String(value[value.index(after: value.startIndex)..<close])
            port = String(value[value.index(close, offsetBy: 2)...])
        } else {
            let pieces = value.split(separator: ":", omittingEmptySubsequences: false)
            guard pieces.count == 2 else { return false }
            host = String(pieces[0]); port = String(pieces[1])
        }
        guard let number = UInt16(port), number > 0 else { return false }
        var ipv4 = in_addr()
        if host.withCString({ inet_pton(AF_INET, $0, &ipv4) }) == 1 {
            let loopback = (UInt32(bigEndian: ipv4.s_addr) >> 24) == 127
            return loopback || allowLAN
        }
        var ipv6 = in6_addr()
        if host.withCString({ inet_pton(AF_INET6, $0, &ipv6) }) == 1 {
            let loopback = withUnsafeBytes(of: ipv6) { bytes in
                bytes.prefix(15).allSatisfy { $0 == 0 } && bytes.last == 1
            }
            return loopback || allowLAN
        }
        return false
    }
    /// Probe a free IPv4 loopback port starting at `preferred` (8281..8299) so
    /// Flash's internal localhost listener never collides with another service.
    static func probeFreeLoopbackPort(preferred: UInt16 = 8281, maxPort: UInt16 = 8299) -> UInt16 {
        for port in preferred...maxPort {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            if fd < 0 { continue }
            defer { Darwin.close(fd) }
            var reuse: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
            let ok = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                }
            }
            if ok { return port }
        }
        return preferred
    }

    let bindAddress: String
    let allowLAN: Bool
    let supportDir: URL
    let modelsDir: URL
    let dbPath: URL
    private var process: Process?

    /// Connect to wildcard listeners through loopback. The internal listener is
    /// always loopback-managed so `aether-flash <agent>` never breaks.
    var localBindAddress: String? {
        if bindAddress.hasPrefix("0.0.0.0:") { return "127.0.0.1:" + bindAddress.dropFirst("0.0.0.0:".count) }
        if bindAddress.hasPrefix("[::]:") { return "[::1]:" + bindAddress.dropFirst("[::]:".count) }
        if Self.validateBind(bindAddress, allowLAN: false) { return bindAddress }
        return nil
    }

    init() {
        let env = ProcessInfo.processInfo.environment
        if let explicit = env["AETHER_FLASH_BIND"], !explicit.isEmpty, explicit.lowercased() != "auto" {
            self.bindAddress = explicit
        } else {
            let port = Self.probeFreeLoopbackPort(preferred: 8281, maxPort: 8299)
            self.bindAddress = "127.0.0.1:\(port)"
        }
        self.allowLAN = env["AETHER_FLASH_ALLOW_LAN"] == "1"
            || UserDefaults.standard.bool(forKey: "AetherFlashAllowLAN")
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.supportDir = env["AETHER_FLASH_DATA_DIR"].map(URL.init(fileURLWithPath:))
            ?? home.appendingPathComponent("Library/Application Support/Aether Flash", isDirectory: true)
        self.modelsDir = env["AETHER_FLASH_MODELS_DIR"].map(URL.init(fileURLWithPath:))
            ?? home.appendingPathComponent("Aether Flash Models", isDirectory: true)
        self.dbPath = supportDir.appendingPathComponent("flash.db")
    }

    func routerBinaryURL() -> URL? {
        if let override = ProcessInfo.processInfo.environment["AETHER_FLASH_ROUTER_BIN"] {
            return URL(fileURLWithPath: override)
        }
        if let bundleBin = Bundle.main.url(forAuxiliaryExecutable: "aether-flash-router") {
            return bundleBin
        }
        let devFallback = FileManager.default.currentDirectoryPath + "/../router/target/debug/aether-flash-router"
        if FileManager.default.isExecutableFile(atPath: devFallback) {
            return URL(fileURLWithPath: devFallback)
        }
        return nil
    }

    func ensureDirectories() throws {
        try FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)
    }

    /// Bootstrap an admin key once if no local key file exists (0600 permissions).
    func ensureAdminKey() -> String? {
        if let envKey = ProcessInfo.processInfo.environment["AETHER_FLASH_API_KEY"], !envKey.isEmpty {
            return envKey
        }
        return ensureKeyFile(filename: "admin.key", label: "flash-app", scope: "admin")?.key
    }

    /// Bootstrap a dedicated inference-scoped key file (0600) for launching Pi
    /// so neither the admin key nor any plaintext secret appears in Terminal commands.
    func ensurePiKeyFile() -> URL? {
        return ensureKeyFile(filename: "pi.key", label: "aether-pi", scope: "inference")?.url
    }

    private func ensureKeyFile(filename: String, label: String, scope: String) -> (url: URL, key: String)? {
        let keyFile = supportDir.appendingPathComponent(filename)
        if let existing = try? String(contentsOf: keyFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           existing.hasPrefix("sk-flash-") {
            return (keyFile, existing)
        }
        guard let bin = routerBinaryURL() else { return nil }
        let proc = Process()
        proc.executableURL = bin
        proc.arguments = ["create-key", label, "--scope", scope]
        var env = ProcessInfo.processInfo.environment
        env["AETHER_FLASH_DB_PATH"] = dbPath.path
        proc.environment = env
        let pipe = Pipe()
        proc.standardOutput = pipe
        do {
            try proc.run()
            proc.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            if let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
               let key = obj["key"] as? String {
                FileManager.default.createFile(atPath: keyFile.path, contents: Data(key.utf8), attributes: [.posixPermissions: 0o600])
                return (keyFile, key)
            }
        } catch {
            return nil
        }
        return nil
    }

    func startIfNeeded() {
        guard process == nil, let bin = routerBinaryURL() else { return }
        try? ensureDirectories()
        let proc = Process()
        proc.executableURL = bin
        var env = ProcessInfo.processInfo.environment
        env["AETHER_FLASH_DB_PATH"] = dbPath.path
        env["AETHER_FLASH_MODELS_DIR"] = modelsDir.path
        env["AETHER_FLASH_BIND"] = bindAddress
        env["AETHER_FLASH_PARENT_PID"] = String(ProcessInfo.processInfo.processIdentifier)
        if allowLAN { env["AETHER_FLASH_ALLOW_LAN"] = "1" }
        if env["AETHER_FLASH_BUNDLED_ENGINES"] == nil, let resources = Bundle.main.resourceURL {
            let enginesDir = resources.appendingPathComponent("engines", isDirectory: true)
            if FileManager.default.fileExists(atPath: enginesDir.path) {
                env["AETHER_FLASH_BUNDLED_ENGINES"] = enginesDir.path
            }
        }
        if let runtime = env["AETHER_FLASH_SPLASH_RUNTIME"], !runtime.isEmpty {
            env["AETHER_FLASH_SPLASH_DATA_DIR"] = env["AETHER_FLASH_SPLASH_DATA_DIR"]
                ?? supportDir.appendingPathComponent("splash-data").path
            env["AETHER_FLASH_SPLASH_ADDR"] = env["AETHER_FLASH_SPLASH_ADDR"] ?? "127.0.0.1:8282"
        }
        proc.environment = env
        try? proc.run()
        self.process = proc
    }

    func stop() {
        guard let proc = process else { return }
        process = nil
        guard proc.isRunning else { return }
        let pid = proc.processIdentifier
        proc.terminate()
        // Wait briefly (max 1.5s) for clean router + Splash teardown without hanging the UI.
        let deadline = Date().addingTimeInterval(1.5)
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if proc.isRunning && pid > 0 {
            Darwin.kill(pid, SIGKILL)
            var status: Int32 = 0
            _ = Darwin.waitpid(pid, &status, WNOHANG)
        }
    }

}
