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
    private var current: (id: Int, caller: String, name: String)?
    /// Wacht kort op de opzoeking, zodat de eerste melding meteen de naam heeft.
    private var pending: Task<Void, Never>?
    private let lookupWait: UInt64 = 2_500_000_000

    private var center: UNUserNotificationCenter { .current() }

    func requestAuthorization() {
        guard !asked else { return }
        asked = true
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { granted, error in
            Task { @MainActor in
                self.authorized = granted
                Log.info("[Melding] toestemming: \(granted ? "ja" : "nee")\(error.map { " (\($0.localizedDescription))" } ?? "")")
            }
        }
    }

    func showRing(id: Int, caller: String, name: String, lookup: Bool) {
        guard useNotification else {
            fallback?.showRing(id: id, caller: caller, name: name, lookup: lookup)
            return
        }
        current = (id, caller, name)
        Sound.playDoorbell(name: config().callerSound, times: 1)
        pending?.cancel()
        guard lookup else {
            post(CallerCard.make(caller: caller, name: name, lookingUp: false, matches: nil, error: nil), id: id)
            return
        }
        // Even wachten op de naam; duurt de opzoeking langer, toon dan het nummer.
        pending = Task { [weak self, lookupWait] in
            try? await Task.sleep(nanoseconds: lookupWait)
            guard let self = self, !Task.isCancelled, self.current?.id == id else { return }
            self.post(CallerCard.make(caller: caller, name: name, lookingUp: true, matches: nil, error: nil), id: id)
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
                             matches: error == nil ? matches : nil, error: error), id: id)
    }

    func ended(id: Int) {
        if !useNotification { fallback?.ended(id: id) }
        // De melding blijft staan: de naam is net tijdens het gesprek handig.
    }

    private func post(_ card: CallerCard, id: Int) {
        let content = UNMutableNotificationContent()
        content.title = "☎️ " + card.title
        content.subtitle = card.number
        content.body = card.notificationBody
        content.threadIdentifier = "beller"
        content.interruptionLevel = .timeSensitive   // ook zichtbaar bij Focus, als toegestaan
        let request = UNNotificationRequest(identifier: "gesprek-\(id)", content: content, trigger: nil)
        center.add(request) { error in
            if let error = error {
                Log.info("[Melding] tonen mislukt: \(error.localizedDescription)")
            }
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
