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
    private var current: (id: Int, caller: String, name: String, key: String)?
    /// Zoveel beller-meldingen blijven in het Berichtencentrum (enkel van vandaag).
    private let keep = 5
    /// Wacht kort op de opzoeking, zodat de eerste melding meteen de naam heeft.
    private var pending: Task<Void, Never>?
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
        guard useNotification else {
            fallback?.showRing(id: id, caller: caller, name: name, lookup: lookup)
            return
        }
        // Eigen sleutel per gesprek: de ids van de server beginnen na een herstart opnieuw.
        let key = "gesprek-\(UUID().uuidString)"
        current = (id, caller, name, key)
        Sound.playDoorbell(name: config().callerSound, times: 1)
        pending?.cancel()
        guard lookup else {
            post(CallerCard.make(caller: caller, name: name, lookingUp: false, matches: nil, error: nil), key: key)
            return
        }
        // Even wachten op de naam; duurt de opzoeking langer, toon dan het nummer.
        pending = Task { [weak self, lookupWait] in
            try? await Task.sleep(nanoseconds: lookupWait)
            guard let self = self, !Task.isCancelled, self.current?.id == id else { return }
            self.post(CallerCard.make(caller: caller, name: name, lookingUp: true, matches: nil, error: nil), key: key)
        }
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
        guard useNotification else {
            fallback?.showLookup(id: id, matches: matches, error: error)
            return
        }
        guard let call = current, call.id == id else { return }   // verouderd antwoord
        pending?.cancel()
        pending = nil
        post(CallerCard.make(caller: call.caller, name: call.name, lookingUp: false,
                             matches: error == nil ? matches : nil, error: error), key: call.key)
    }

    func ended(id: Int) {
        if !useNotification { fallback?.ended(id: id) }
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
