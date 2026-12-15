import AppKit
import DeurbelCore
import UserNotifications

/// Toont een binnenkomend telefoongesprek als macOS-melding. Eerst het nummer;
/// komt de DentAdmin-opzoeking binnen, dan vervangt een nieuwe melding met
/// dezelfde id de vorige (naam en volgende afspraak). De meldingen blijven in
/// het Berichtencentrum staan om later terug te lezen.
///
/// Staat "als melding" uit, of weigert macOS meldingen, dan komt de popup.
@MainActor
final class CallerNotifier: NSObject {
    var config: () -> AppConfig = { AppConfig() }
    /// Valt terug op de popup als meldingen niet mogen.
    var fallback: CallerPopupController?

    private(set) var authorized = false
    private var asked = false
    /// Melding als dat ingesteld is én macOS het toelaat; anders de popup.
    private var useNotification: Bool { config().callerAsNotification && authorized }
    /// Gesprekken die nog op hun opzoeking wachten, per id van de server: er
    /// kunnen er meerdere tegelijk binnenkomen, elk met een eigen melding.
    private struct Call {
        let caller: String
        let name: String
        let key: String
        /// Wacht kort op de opzoeking, zodat de eerste melding meteen de naam heeft.
        var pending: Task<Void, Never>?
    }
    private var calls: [Int: Call] = [:]
    /// Zoveel beller-meldingen blijven in het Berichtencentrum (enkel van vandaag).
    private let keep = 5
    private let lookupWait: UInt64 = 2_500_000_000

    private var center: UNUserNotificationCenter { .current() }

    // Alle antwoorden van UNUserNotificationCenter komen op een andere thread.
    // Daarom zijn die closures @Sendable: anders erven ze in Swift 6 de
    // MainActor en stopt de app met een crash zodra macOS antwoordt
    // (gebeurde bij de eerste keer "Sta toe").
    func requestAuthorization() {
        guard !asked else { return }
        asked = true
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { @Sendable granted, error in
            Task { @MainActor in
                self.authorized = granted
                if granted { self.cleanUp() }   // meldingen van vorige dagen weg
                Log.info("[Melding] toestemming: \(granted ? "ja" : "nee")\(error.map { " (\($0.localizedDescription))" } ?? "")")
            }
        }
    }

    func showRing(id: Int, caller: String, name: String, lookup: Bool) {
        if config().callerAsNotification && !authorized { refreshAuthorization() }
        calls.removeValue(forKey: id)?.pending?.cancel()   // zelfde id na een serverherstart
        guard useNotification else {
            fallback?.showRing(id: id, caller: caller, name: name, lookup: lookup)
            return
        }
        // Eigen sleutel per gesprek: de ids van de server beginnen na een herstart opnieuw.
        let key = "gesprek-\(UUID().uuidString)"
        Sound.playDoorbell(name: config().callerSound, times: 1)
        guard lookup else {
            post(CallerCard.make(caller: caller, name: name, lookingUp: false, matches: nil, error: nil), key: key)
            return
        }
        // Even wachten op de naam; duurt de opzoeking langer, toon dan het nummer.
        let pending = Task { [weak self, lookupWait] in
            try? await Task.sleep(nanoseconds: lookupWait)
            guard let self = self, !Task.isCancelled else { return }
            self.post(CallerCard.make(caller: caller, name: name, lookingUp: true, matches: nil, error: nil), key: key)
        }
        calls[id] = Call(caller: caller, name: name, key: key, pending: pending)
    }

    /// Wie meldingen eerst weigerde en ze later in Systeeminstellingen
    /// aanzet, krijgt ze vanaf het volgende gesprek (zonder herstart).
    private func refreshAuthorization() {
        center.getNotificationSettings { @Sendable settings in
            let ok = settings.authorizationStatus == .authorized
            Task { @MainActor in
                if ok && !self.authorized { Log.info("[Melding] toestemming alsnog gekregen") }
                self.authorized = ok
            }
        }
    }

    func showLookup(id: Int, matches: [PatientMatch], error: String?) {
        // Het antwoord gaat naar waar het gesprek getoond werd, ook als de
        // toestemming voor meldingen intussen veranderde. De popup negeert zelf
        // een antwoord van een vorig gesprek.
        guard let call = calls.removeValue(forKey: id) else {
            fallback?.showLookup(id: id, matches: matches, error: error)
            return
        }
        call.pending?.cancel()
        post(CallerCard.make(caller: call.caller, name: call.name, lookingUp: false,
                             matches: error == nil ? matches : nil, error: error), key: call.key)
    }

    func ended(id: Int) {
        if calls[id] == nil { fallback?.ended(id: id) }
        // De melding blijft staan: de naam is net tijdens het gesprek handig.
    }

    private func post(_ card: CallerCard, key: String) {
        let content = UNMutableNotificationContent()
        content.title = card.title
        content.subtitle = card.number
        content.body = card.notificationBody
        content.threadIdentifier = "beller"
        content.interruptionLevel = .timeSensitive   // ook zichtbaar bij Focus, als toegestaan
        let request = UNNotificationRequest(identifier: key, content: content, trigger: nil)
        center.add(request) { @Sendable error in
            if let error = error {
                Log.info("[Melding] tonen mislukt: \(error.localizedDescription)")
            }
            Task { @MainActor in self.cleanUp(newest: key) }
        }
    }

    /// Ruim het Berichtencentrum op: enkel de laatste `keep` beller-meldingen
    /// van vandaag blijven staan.
    /// `newest` telt altijd mee: net na `add` staat die soms nog niet in de
    /// lijst van afgeleverde meldingen, en dan bleef er één te veel staan.
    func cleanUp(newest: String? = nil) {
        let keep = newest == nil ? self.keep : self.keep - 1
        center.getDeliveredNotifications { @Sendable delivered in
            let calls = delivered
                .filter { $0.request.identifier.hasPrefix("gesprek-") && $0.request.identifier != newest }
                .sorted { $0.date > $1.date }
            let today = Calendar.current.startOfDay(for: Date())
            let old = calls.enumerated()
                .filter { index, n in index >= keep || n.date < today }
                .map { $0.element.request.identifier }
            if !old.isEmpty {
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: old)
            }
        }
    }

    /// Alle beller-meldingen wissen (menu).
    func clearAll() {
        center.getDeliveredNotifications { @Sendable delivered in
            let ids = delivered.map(\.request.identifier).filter { $0.hasPrefix("gesprek-") }
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
        }
    }
}

extension CallerNotifier: UNUserNotificationCenterDelegate {
    /// Ook tonen als de app (bv. het instellingenvenster) vooraan staat.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler:
                                                @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }
}
