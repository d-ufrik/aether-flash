import AppKit

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let delegate = MenubarApp()
    app.delegate = delegate
    app.run()
}
