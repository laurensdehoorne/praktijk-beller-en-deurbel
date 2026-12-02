import AppKit
import DeurbelCore
import ServiceManagement
import SwiftUI

@MainActor
final class SettingsModel: ObservableObject {
    @Published var serverURL: String
    @Published var apiToken: String
    @Published var cameraSnapshot: String
    @Published var timeout: Int
    @Published var sound: String
    @Published var doorbellEnabled: Bool
    @Published var callerEnabled: Bool
    @Published var callerTimeout: Int
    @Published var callerSound: String
    @Published var callerAsNotification: Bool
    @Published var openAtLogin: Bool
    @Published var error: String?

    init(_ c: AppConfig) {
        serverURL = c.serverURL
        apiToken = c.apiToken
        cameraSnapshot = c.cameraSnapshot
        timeout = c.timeout
        sound = Sound.systemSounds.contains(c.sound) ? c.sound : AppConfig.defaultSound
        doorbellEnabled = c.doorbellEnabled
        callerEnabled = c.callerEnabled
        callerTimeout = c.callerTimeout
        callerAsNotification = c.callerAsNotification
        callerSound = Sound.systemSounds.contains(c.callerSound) ? c.callerSound : AppConfig.defaultCallerSound
        openAtLogin = SMAppService.mainApp.status == .enabled
    }

    func makeConfig() -> AppConfig {
        var c = AppConfig()
        c.serverURL = URLTools.normalize(serverURL)
        c.apiToken = apiToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let cam = cameraSnapshot.trimmingCharacters(in: .whitespacesAndNewlines)
        c.cameraSnapshot = cam.isEmpty ? AppConfig.defaultCamera : cam
        c.timeout = min(300, max(5, timeout))
        c.sound = sound
        c.doorbellEnabled = doorbellEnabled
        c.callerEnabled = callerEnabled
        c.callerTimeout = min(300, max(5, callerTimeout))
        c.callerSound = callerSound
        c.callerAsNotification = callerAsNotification
        return c
    }
}

struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    let onCancel: () -> Void
    let onSave: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("Server") {
                    TextField("Adres", text: $model.serverURL, prompt: Text("http://<server>:8099"))
                    SecureField("API-token", text: $model.apiToken,
                                prompt: Text("API_TOKEN uit de .env van de server"))
                }
                Section {
                    Toggle("Deurbel op deze Mac", isOn: $model.doorbellEnabled)
                    if model.doorbellEnabled {
                        TextField("Camera (snapshot-URL)", text: $model.cameraSnapshot,
                                  prompt: Text(AppConfig.defaultCamera))
                        Stepper(value: $model.timeout, in: 5...300, step: 5) {
                            Text("Sluit automatisch na \(model.timeout) sec")
                        }
                        HStack {
                            Picker("Geluid", selection: $model.sound) {
                                ForEach(Sound.systemSounds, id: \.self) { Text($0).tag($0) }
                            }
                            Button("▶ Test") { Sound.playDoorbell(name: model.sound) }
                        }
                    }
                } header: {
                    Text("Deurbel")
                } footer: {
                    Text("Popup met camerabeeld en \"Open deur\" als er aangebeld wordt.")
                }
                Section {
                    Toggle("Beller op deze Mac", isOn: $model.callerEnabled)
                    if model.callerEnabled {
                        Toggle("Als macOS-melding", isOn: $model.callerAsNotification)
                        if !model.callerAsNotification {
                            Stepper(value: $model.callerTimeout, in: 5...300, step: 5) {
                                Text("Popup sluit na \(model.callerTimeout) sec")
                            }
                        }
                        HStack {
                            Picker("Geluid", selection: $model.callerSound) {
                                ForEach(Sound.systemSounds, id: \.self) { Text($0).tag($0) }
                            }
                            Button("▶ Test") { Sound.playDoorbell(name: model.callerSound, times: 1) }
                        }
                    }
                } header: {
                    Text("Beller")
                } footer: {
                    Text(model.callerAsNotification
                         ? "Toont wie er belt als melding (met de patiënt uit DentAdmin). Hoe lang ze blijft staan kies je in Systeeminstellingen › Berichtgeving: \"Waarschuwingen\" blijft staan tot je ze wegklikt."
                         : "Toont wie er belt in een popup, met de patiënt uit DentAdmin.")
                }
                Section {
                    Toggle("Open bij inloggen", isOn: $model.openAtLogin)
                }
            }
            .formStyle(.grouped)
            .frame(maxHeight: .infinity)   // Form heeft zelf geen hoogte: vul het venster

            if let error = model.error {
                Text(error).foregroundStyle(.red).font(.callout).padding(.bottom, 6)
            }

            HStack {
                Spacer()
                Button("Annuleren", action: onCancel).keyboardShortcut(.cancelAction)
                Button("Opslaan", action: onSave).keyboardShortcut(.defaultAction)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(minWidth: 520, idealWidth: 520, minHeight: 420, idealHeight: 720)
    }
}

/// Niet-modaal venster: een binnenkomende oproep blijft bedienbaar terwijl
/// de instellingen openstaan.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var model: SettingsModel?
    var onSaved: (AppConfig) -> Void = { _ in }

    func show(config: AppConfig) {
        if let window = window {
            bringToFront(window)
            return
        }
        let model = SettingsModel(config)
        self.model = model
        let view = SettingsView(model: model,
                                onCancel: { [weak self] in self?.window?.close() },
                                onSave: { [weak self] in self?.save() })
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 720),
                         styleMask: [.titled, .closable, .resizable],
                         backing: .buffered, defer: false)
        w.title = "Instellingen — Praktijk Beller en Deurbel"
        w.contentView = NSHostingView(rootView: view)
        w.setContentSize(NSSize(width: 520, height: 720))
        w.contentMinSize = NSSize(width: 520, height: 420)
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.center()
        window = w
        bringToFront(w)
    }

    /// Een menubalk-app wordt niet altijd vooraan gezet (zeker bij de eerste
    /// start of vanuit Terminal): het venster zou dan achter de rest verdwijnen.
    private func bringToFront(_ w: NSWindow) {
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
        w.orderFrontRegardless()
    }

    private func save() {
        guard let model = model else { return }
        let c = model.makeConfig()
        var missing: [String] = []
        if c.serverURL.isEmpty { missing.append("het adres van de server") }
        if c.apiToken.isEmpty { missing.append("het API-token") }
        if !missing.isEmpty {
            model.error = "Vul " + missing.joined(separator: " en ") + " in."
            return
        }
        applyLoginItem(model.openAtLogin)
        onSaved(c)
        window?.close()
    }

    private func applyLoginItem(_ enabled: Bool) {
        let service = SMAppService.mainApp
        do {
            if enabled && service.status != .enabled {
                try service.register()
            } else if !enabled && service.status == .enabled {
                try service.unregister()
            }
        } catch {
            Log.info("[Login] open bij inloggen aanpassen mislukt: \(error.localizedDescription)")
        }
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
        model = nil
    }
}
