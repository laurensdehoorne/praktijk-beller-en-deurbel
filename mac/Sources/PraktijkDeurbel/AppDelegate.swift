import AppKit
import DeurbelCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = ConfigStore()
    private var config = AppConfig()
    private let popup = PopupController()
    private let callerPopup = CallerPopupController()
    private let callerNotifier = CallerNotifier()
    private let settings = SettingsWindowController()
    private let updater = Updater()
    private lazy var client = ServerClient(config: { [unowned self] in self.config })

    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private let statusLine = NSMenuItem(title: "Verbinden met de server…", action: nil, keyEquivalent: "")
    private var level: StatusLevel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        Log.info("=== Praktijk Beller en Deurbel \(version) gestart ===")
        config = store.load()

        setupMainMenu()
        setupStatusItem()
        popup.config = { [unowned self] in self.config }
        popup.openDoor = { [unowned self] in await self.client.openDoor() }

        callerPopup.config = { [unowned self] in self.config }
        callerNotifier.config = { [unowned self] in self.config }
        callerNotifier.fallback = callerPopup
        // Bij de eerste start pas na het opslaan van de instellingen vragen: de
        // vraag van macOS duwt het instellingenvenster anders naar achter.
        if config.isComplete && config.callerEnabled && config.callerAsNotification {
            callerNotifier.requestAuthorization()
        }

        wireClient()
        updater.canRestartNow = { [unowned self] in !self.popup.isVisible }
        updater.onChange = { [weak self] in self?.updateMenu() }
        updater.start()
        settings.onSaved = { [weak self] newConfig in self?.apply(newConfig) }

        if config.isComplete {
            setStatus(.connecting, "Verbinden met de server…")
            client.restart()
        } else {
            setStatus(.offline, "Niet ingesteld — open Instellingen…")
            settings.show(config: config)
        }
    }

    // MARK: Koppelingen

    /// Meldingen van de server naar de juiste popup of melding, volgens de
    /// functies die deze Mac gebruikt.
    private func wireClient() {
        client.onStatus = { [weak self] level, text in self?.setStatus(level, text) }
        client.onRing = { [weak self] caller in
            guard let self = self, self.config.doorbellEnabled else { return }
            self.popup.showCall(caller: caller)
        }
        client.onCallEnded = { [weak self] in self?.popup.callEnded() }
        client.onPhoneRing = { [weak self] id, caller, name, lookup in
            guard let self = self, self.config.callerEnabled else { return }
            self.callerNotifier.showRing(id: id, caller: caller, name: name, lookup: lookup)
        }
        client.onPhoneCaller = { [weak self] id, matches, error in
            guard let self = self, self.config.callerEnabled else { return }
            self.callerNotifier.showLookup(id: id, matches: matches, error: error)
        }
        client.onPhoneEnded = { [weak self] id in self?.callerNotifier.ended(id: id) }
    }

    /// Nieuwe instellingen opslaan en meteen toepassen.
    private func apply(_ new: AppConfig) {
        store.save(new)
        config = new
        Log.info("[Config] instellingen opgeslagen (deurbel \(new.doorbellEnabled ? "aan" : "uit"), beller \(new.callerEnabled ? "aan" : "uit"))")
        if !new.doorbellEnabled { popup.close() }
        if !new.callerEnabled { callerPopup.close() }
        if new.callerEnabled && new.callerAsNotification { callerNotifier.requestAuthorization() }
        updateMenu()
        setStatus(.connecting, "Verbinden met de server…")
        client.restart()   // nieuwe URL/token meteen gebruiken
    }

    // MARK: Hoofdmenu

    /// Een menubalk-app toont geen hoofdmenu, maar zonder "Wijzig"-menu werken
    /// knippen/kopiëren/plakken (Cmd-X/C/V/A/Z) niet in de tekstvelden.
    private func setupMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Stop Praktijk Beller en Deurbel",
                        action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Wijzig")
        edit.addItem(withTitle: "Herstel", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Opnieuw", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Knip", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Kopieer", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Plak", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Selecteer alles", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Venster")
        windowMenu.addItem(withTitle: "Sluit venster", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        NSApp.mainMenu = main
    }

    // MARK: Menubalk

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.target = self
        statusItem.button?.action = #selector(statusItemClicked)
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])

        statusLine.isEnabled = false
        // Zelf bepalen wat aan/uit staat (de update-items tijdens het installeren).
        menu.autoenablesItems = false
        menu.addItem(statusLine)
        menu.addItem(.separator())
        menu.addItem(liveItem)
        menu.addItem(callerTestItem)
        menu.addItem(callerClearItem)
        menu.addItem(withTitle: "Instellingen…", action: #selector(openSettings), keyEquivalent: ",")
        menu.addItem(.separator())
        menu.addItem(updateItem)
        menu.addItem(checkUpdatesItem)
        menu.addItem(versionItem)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Stop Praktijk Beller en Deurbel", action: #selector(quit), keyEquivalent: "q")
        for item in menu.items where item.action != nil { item.target = self }
        updateMenu()
    }

    private lazy var liveItem = NSMenuItem(title: "Camerabeeld tonen", action: #selector(toggleLive), keyEquivalent: "")
    private lazy var callerClearItem = NSMenuItem(title: "Beller-meldingen wissen", action: #selector(clearCallerNotifications), keyEquivalent: "")
    private lazy var callerTestItem = NSMenuItem(title: "Beller testen", action: #selector(testCaller), keyEquivalent: "")

    private lazy var updateItem = NSMenuItem(title: "", action: #selector(installUpdate), keyEquivalent: "")
    private lazy var checkUpdatesItem = NSMenuItem(title: "Zoek naar updates", action: #selector(checkForUpdates), keyEquivalent: "")
    private lazy var versionItem: NSMenuItem = {
        let item = NSMenuItem(title: "Versie \(updater.currentVersion)", action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }()

    private func updateMenu() {
        switch updater.state {
        case .available(let release):
            updateItem.title = "Update naar \(release.version) installeren…"
            updateItem.isEnabled = true
            updateItem.isHidden = false
        case .installing(_, let text):
            updateItem.title = text
            updateItem.isEnabled = false
            updateItem.isHidden = false
        case .idle, .checking:
            updateItem.isHidden = true
        }
        checkUpdatesItem.isHidden = !updater.isEnabled
        checkUpdatesItem.title = updater.state == .checking ? "Zoeken naar updates…" : "Zoek naar updates"
        switch updater.state {
        case .idle, .available: checkUpdatesItem.isEnabled = true
        case .checking, .installing: checkUpdatesItem.isEnabled = false
        }

        liveItem.isHidden = !config.doorbellEnabled
        callerTestItem.isHidden = !config.callerEnabled
        callerClearItem.isHidden = !config.callerEnabled || !config.callerAsNotification
        if let status = client.lastStatus {
            let (level, text) = StatusLevel.from(status, features: config.features)
            setStatus(level, text)
        }
    }

    @objc private func clearCallerNotifications() {
        callerNotifier.clearAll()
    }

    /// Toont een voorbeeld van de beller-popup (zonder server of DentAdmin).
    @objc private func testCaller() {
        callerNotifier.showRing(id: -1, caller: "0470 12 34 56", name: "", lookup: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.callerNotifier.showLookup(id: -1, matches: [
                PatientMatch(naam: "Voorbeeld", voornaam: "Jan",
                             nextAppointment: "wo 09/12 09:30 — Controle",
                             labelColor: "#6be941", label: "Nog bevestigen"),
            ], error: nil)
        }
    }

    /// Linksklik: live camerabeeld aan/uit. Rechtsklik (of ctrl-klik): menu.
    /// Zonder deurbel op deze Mac opent ook linksklik het menu.
    @objc private func statusItemClicked() {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true
            || !config.doorbellEnabled {
            statusItem.menu = menu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
        } else {
            toggleLive()
        }
    }

    @objc private func toggleLive() {
        if popup.isVisible { popup.close() } else { popup.showLive() }
    }

    @objc private func installUpdate() {
        updater.install()
    }

    @objc private func checkForUpdates() {
        updater.check(userInitiated: true)
    }

    @objc private func openSettings() {
        settings.show(config: config)
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    private func setStatus(_ newLevel: StatusLevel, _ text: String) {
        statusLine.title = text
        statusItem.button?.toolTip = "Praktijk Beller en Deurbel — \(text)"
        if newLevel != level {
            level = newLevel
            statusItem.button?.image = Self.icon(for: newLevel)
            Log.info("[Status] \(newLevel.rawValue): \(text)")
        }
    }

    private static func icon(for level: StatusLevel) -> NSImage {
        let color: NSColor
        switch level {
        case .ok: color = .systemGreen
        case .warn: color = .systemOrange
        case .offline: color = .systemRed
        case .connecting: color = .systemGray
        }
        // Gekleurd belletje (SF Symbol); valt terug op een bolletje.
        let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
            .applying(.init(paletteColors: [color]))
        let image = NSImage(systemSymbolName: "bell.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
            ?? NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
                color.setFill()
                NSBezierPath(ovalIn: rect.insetBy(dx: 3, dy: 3)).fill()
                return true
            }
        image.isTemplate = false   // anders kleurt macOS het zwart/wit
        image.accessibilityDescription = "Status: \(level.rawValue)"
        return image
    }
}
