import AppKit
import CTermPTY
import Darwin
import Foundation
import SwiftUI
import WebKit

private final class WeakScriptMessageProxy: NSObject, WKScriptMessageHandler {
    weak var target: (any WKScriptMessageHandler)?
    init(target: (any WKScriptMessageHandler)? = nil) { self.target = target }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

@MainActor
final class TerminalSession: NSObject, ObservableObject, Identifiable, WKScriptMessageHandler {
    let id = UUID()
    @Published var title: String
    @Published var subtitle: String
    @Published var isRunning: Bool = false
    @Published var exitCode: Int32?

    let command: String?
    let extraEnv: [String: String]
    let workingDirectory: String
    let webView: WKWebView

    private let messageController: WKUserContentController
    private var masterFD: Int32 = -1
    private var childPID: pid_t = -1
    private var procSource: DispatchSourceProcess?
    private let ioQueue = DispatchQueue(label: "ai.aether.flash.pty.io", qos: .userInitiated)
    private let readQueue = DispatchQueue(label: "ai.aether.flash.pty.read", qos: .userInitiated)
    private var hasLoadedHTML = false
    private var webReady = false
    private var pendingChunks: [String] = []
    private var cols: UInt16 = 100
    private var rows: UInt16 = 30

    init(title: String, subtitle: String, command: String?, extraEnv: [String: String] = [:], workingDirectory: String? = nil) {
        self.title = title
        self.subtitle = subtitle
        self.command = command
        self.extraEnv = extraEnv
        self.workingDirectory = workingDirectory ?? FileManager.default.homeDirectoryForCurrentUser.path

        let proxy = WeakScriptMessageProxy()
        let config = WKWebViewConfiguration()
        for name in ["ptyInput", "ptyResize", "ptyTitle", "ptyReady", "ptyError"] {
            config.userContentController.add(proxy, name: name)
        }
        let wv = WKWebView(frame: NSRect(x: 0, y: 0, width: 960, height: 600), configuration: config)
        self.messageController = config.userContentController
        self.webView = wv

        super.init()

        proxy.target = self
    }

    func loadIfNeeded() {
        guard !hasLoadedHTML else { return }
        hasLoadedHTML = true
        webView.loadHTMLString(WTermBundle.html, baseURL: URL(string: "http://localhost/"))
    }

    func focus() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.webView.window?.makeFirstResponder(self.webView)
            self.webView.evaluateJavaScript("window.__flashTermFocus && window.__flashTermFocus();", completionHandler: nil)
        }
    }

    func clearScreen() {
        webView.evaluateJavaScript("window.__flashTermClear && window.__flashTermClear();", completionHandler: nil)
    }

    func restart() {
        stopProcess()
        exitCode = nil
        clearScreen()
        startProcess()
        focus()
    }

    func terminate() {
        stopProcess()
        for name in ["ptyInput", "ptyResize", "ptyTitle", "ptyReady", "ptyError"] {
            messageController.removeScriptMessageHandler(forName: name)
        }
    }

    // MARK: - WKScriptMessageHandler
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        handleMessage(name: message.name, body: message.body)
    }

    private func handleMessage(name: String, body: Any) {
        switch name {
        case "ptyReady":
            webReady = true
            if let dict = body as? [String: Any],
               let c = dict["cols"] as? Int,
               let r = dict["rows"] as? Int,
               c > 0, r > 0 {
                cols = UInt16(clamping: c)
                rows = UInt16(clamping: r)
            }
            if childPID < 0 && exitCode == nil {
                startProcess()
            } else if masterFD >= 0 {
                _ = cterm_resize_pty(masterFD, cols, rows)
            }
            if !pendingChunks.isEmpty {
                let queued = pendingChunks
                pendingChunks.removeAll()
                for b64 in queued {
                    pushBase64ToWeb(b64)
                }
            }
            focus()

        case "ptyError":
            if let msg = body as? String {
                NSLog("AetherFlash wterm error: %@", msg)
            }

        case "ptyInput":
            guard let text = body as? String, !text.isEmpty else { return }
            writeInput(Data(text.utf8))

        case "ptyResize":
            guard let dict = body as? [String: Any],
                  let c = dict["cols"] as? Int,
                  let r = dict["rows"] as? Int,
                  c > 0, r > 0 else { return }
            cols = UInt16(clamping: c)
            rows = UInt16(clamping: r)
            if masterFD >= 0 {
                _ = cterm_resize_pty(masterFD, cols, rows)
            }

        case "ptyTitle":
            if let next = body as? String, !next.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                subtitle = next
            }

        default:
            break
        }
    }

    // MARK: - PTY Lifecycle
    private func startProcess() {
        var env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let existingPath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        let extraPaths = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(home)/.local/bin",
            "\(home)/.cargo/bin",
            "\(home)/.npm-global/bin",
        ]
        let mergedPath = (extraPaths + [existingPath]).joined(separator: ":")
        env["PATH"] = mergedPath
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
        env["HOME"] = home
        for (k, v) in extraEnv {
            env[k] = v
        }

        let shellPath = "/bin/zsh"
        let argvStrings: [String]
        if let command, !command.isEmpty {
            argvStrings = [shellPath, "-c", command]
        } else {
            argvStrings = [shellPath, "-l"]
        }
        let envStrings = env.map { "\($0.key)=\($0.value)" }

        let cArgv = argvStrings.map { strdup($0) } + [nil]
        let cEnvp = envStrings.map { strdup($0) } + [nil]
        defer {
            for ptr in cArgv { free(ptr) }
            for ptr in cEnvp { free(ptr) }
        }

        var fd: Int32 = -1
        let pid = workingDirectory.withCString { cwdPtr in
            cArgv.withUnsafeBufferPointer { argvBuf in
                cEnvp.withUnsafeBufferPointer { envBuf in
                    cterm_spawn_pty(
                        argvBuf.baseAddress,
                        envBuf.baseAddress,
                        cwdPtr,
                        cols,
                        rows,
                        &fd
                    )
                }
            }
        }

        guard pid > 0, fd >= 0 else {
            appendNotice("\r\n\u{1B}[31mFailed to start terminal session.\u{1B}[0m\r\n")
            isRunning = false
            return
        }

        self.childPID = pid
        self.masterFD = fd
        self.isRunning = true

        readQueue.async { [weak self] in
            var buf = [UInt8](repeating: 0, count: 16384)
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            while true {
                pfd.revents = 0
                let ready = Darwin.poll(&pfd, 1, 200)
                if ready < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if ready == 0 {
                    if self == nil { break }
                    continue
                }
                if (pfd.revents & Int16(POLLIN)) != 0 {
                    var chunk = Data()
                    while true {
                        let n = Darwin.read(fd, &buf, buf.count)
                        if n > 0 {
                            chunk.append(contentsOf: buf[0..<n])
                        } else {
                            break
                        }
                    }
                    if !chunk.isEmpty {
                        let b64 = chunk.base64EncodedString()
                        Task { @MainActor [weak self] in
                            self?.deliverBase64(b64)
                        }
                    }
                }
                if (pfd.revents & Int16(POLLHUP | POLLERR | POLLNVAL)) != 0 {
                    break
                }
            }
        }

        let pSource = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: ioQueue)
        pSource.setEventHandler { [weak self] in
            var status: Int32 = 0
            _ = Darwin.waitpid(pid, &status, WNOHANG)
            let code: Int32
            if (status & 0x7f) == 0 {
                code = (status >> 8) & 0xff
            } else {
                code = 128 + (status & 0x7f)
            }
            // Drain any remaining PTY bytes before closing masterFD so fast-exiting
            // commands always show their stdout/stderr error message.
            var trailing = Data()
            var buf = [UInt8](repeating: 0, count: 16384)
            for _ in 0..<8 {
                let n = Darwin.read(fd, &buf, buf.count)
                if n > 0 {
                    trailing.append(contentsOf: buf[0..<n])
                } else {
                    break
                }
            }
            let trailingB64 = trailing.isEmpty ? nil : trailing.base64EncodedString()
            Task { @MainActor [weak self] in
                if let trailingB64 {
                    self?.deliverBase64(trailingB64)
                }
                self?.handleProcessExit(code: code)
            }
        }
        self.procSource = pSource
        pSource.resume()
    }

    private func handleProcessExit(code: Int32) {
        isRunning = false
        exitCode = code
        childPID = -1
        procSource?.cancel()
        procSource = nil
        if masterFD >= 0 {
            Darwin.close(masterFD)
            masterFD = -1
        }
        appendNotice("\r\n\u{1B}[90m[Session exited with status \(code) — click Restart to run again]\u{1B}[0m\r\n")
    }

    private func stopProcess() {
        let pid = childPID
        childPID = -1
        isRunning = false

        procSource?.cancel()
        procSource = nil
        if masterFD >= 0 {
            Darwin.close(masterFD)
            masterFD = -1
        }

        if pid > 0 {
            Darwin.kill(-pid, SIGHUP)
            Darwin.kill(pid, SIGTERM)
            var status: Int32 = 0
            _ = Darwin.waitpid(pid, &status, WNOHANG)
        }
    }

    private func writeInput(_ data: Data) {
        let fd = masterFD
        guard fd >= 0 else { return }
        ioQueue.async {
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < data.count {
                    let n = Darwin.write(fd, base.advanced(by: written), data.count - written)
                    if n > 0 {
                        written += n
                    } else if errno == EINTR || errno == EAGAIN {
                        usleep(1000)
                    } else {
                        break
                    }
                }
            }
        }
    }

    private func appendNotice(_ text: String) {
        deliverBase64(Data(text.utf8).base64EncodedString())
    }

    private func deliverBase64(_ b64: String) {
        if webReady {
            pushBase64ToWeb(b64)
        } else {
            pendingChunks.append(b64)
        }
    }

    private func pushBase64ToWeb(_ b64: String) {
        webView.evaluateJavaScript("window.__flashTermWriteBase64('\(b64)');", completionHandler: nil)
    }
}

@MainActor
final class TerminalWorkspace: ObservableObject {
    @Published var sessions: [TerminalSession] = []
    @Published var activeSessionID: UUID?

    var activeSession: TerminalSession? {
        sessions.first(where: { $0.id == activeSessionID }) ?? sessions.first
    }

    var hasRunningSessions: Bool {
        sessions.contains(where: \.isRunning)
    }

    @discardableResult
    func openSession(title: String, subtitle: String, command: String?, extraEnv: [String: String] = [:]) -> TerminalSession {
        let session = TerminalSession(title: title, subtitle: subtitle, command: command, extraEnv: extraEnv)
        sessions.append(session)
        activeSessionID = session.id
        return session
    }

    func openShell() {
        openSession(title: "Shell", subtitle: "zsh", command: nil)
    }

    func closeSession(_ id: UUID) {
        guard let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
        let removed = sessions.remove(at: idx)
        removed.terminate()
        if activeSessionID == id {
            activeSessionID = sessions.last?.id
        }
    }

    func terminateAll() {
        for session in sessions {
            session.terminate()
        }
        sessions.removeAll()
        activeSessionID = nil
    }
}

struct WTermWebViewRepresentable: NSViewRepresentable {
    let session: TerminalSession

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        embed(session.webView, in: container)
        DispatchQueue.main.async { session.loadIfNeeded() }
        return container
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if session.webView.superview !== nsView {
            embed(session.webView, in: nsView)
        }
        DispatchQueue.main.async { session.loadIfNeeded() }
    }

    private func embed(_ child: WKWebView, in parent: NSView) {
        parent.subviews.forEach { $0.removeFromSuperview() }
        child.removeFromSuperview()
        child.translatesAutoresizingMaskIntoConstraints = false
        parent.addSubview(child)
        NSLayoutConstraint.activate([
            child.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
            child.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
            child.topAnchor.constraint(equalTo: parent.topAnchor),
            child.bottomAnchor.constraint(equalTo: parent.bottomAnchor),
        ])
    }
}
