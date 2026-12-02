import AppKit

// Menubalk-app zonder Dock-icoon (ook als het binaire bestand los draait;
// in de .app zorgt LSUIElement in Info.plist hier ook voor).
MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
