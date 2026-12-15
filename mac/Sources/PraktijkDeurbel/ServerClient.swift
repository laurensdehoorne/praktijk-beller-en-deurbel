import DeurbelCore
import Foundation

/// Tijdstip van de laatste pong (enkel op de main thread aangepast).
@MainActor
private final class PongClock {
    var last = Date()
}

/// Houdt een WebSocket open naar <server>/api/events en zet de meldingen om in
/// callbacks (altijd op de main thread). Verbindt zelf opnieuw na elke fout.
@MainActor
final class ServerClient {
    var onStatus: ((StatusLevel, String) -> Void)?
    var onRing: ((String) -> Void)?
    var onCallEnded: (() -> Void)?
    var onPhoneRing: ((_ id: Int, _ caller: String, _ name: String, _ lookup: Bool) -> Void)?
    var onPhoneCaller: ((_ id: Int, _ matches: [PatientMatch], _ error: String?) -> Void)?
    var onPhoneEnded: ((_ id: Int) -> Void)?

    /// Laatst ontvangen status, om de stip te herberekenen als de functies
    /// van deze Mac veranderen.
    private(set) var lastStatus: ServerStatus?

    private let config: () -> AppConfig
    private var loop: Task<Void, Never>?
    private var socket: URLSessionWebSocketTask?
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 15
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()

    init(config: @escaping () -> AppConfig) {
        self.config = config
    }

    /// (Her)start de verbindingslus, bv. na gewijzigde instellingen.
    func restart() {
        loop?.cancel()
        socket?.cancel(with: .goingAway, reason: nil)
        lastStatus = nil
        loop = Task { [weak self] in await self?.run() }
    }

    private func run() async {
        var delay: UInt64 = 2
        while !Task.isCancelled {
            let reason = await connectOnce(resetDelay: { delay = 2 })
            if Task.isCancelled { return }
            lastStatus = nil   // anders zet een menu-update de stip weer op groen
            Log.info("[Server] \(reason) — opnieuw in \(delay)s")
            onStatus?(.offline, reason)
            try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
            delay = min(delay * 2, 15)
        }
    }

    /// Eén verbinding, tot ze wegvalt. Geeft de reden terug.
    private func connectOnce(resetDelay: () -> Void) async -> String {
        let cfg = config()
        guard let url = URLTools.eventsURL(server: cfg.serverURL), !cfg.apiToken.isEmpty else {
            return "Geen server ingesteld"
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.setValue("Bearer \(cfg.apiToken)", forHTTPHeaderField: "Authorization")
        let ws = session.webSocketTask(with: request)
        socket = ws
        ws.resume()

        let watchdog = startWatchdog(for: ws)
        defer {
            watchdog.cancel()
            ws.cancel(with: .goingAway, reason: nil)
            if socket === ws { socket = nil }
        }

        var connected = false
        do {
            while true {
                let message = try await ws.receive()
                if !connected {
                    connected = true
                    resetDelay()
                    Log.info("[Server] verbonden met \(cfg.serverURL)")
                }
                if case .string(let text) = message {
                    handle(ServerEvent.parse(text))
                }
            }
        } catch {
            if let http = ws.response as? HTTPURLResponse, http.statusCode == 401 {
                return "Server weigert het token — controleer de instellingen"
            }
            if !connected {
                return "Server onbereikbaar (\(error.localizedDescription))"
            }
            return "Verbinding met de server verbroken"
        }
    }

    /// Elke 20s een ping; blijft de pong 45s uit, dan is de verbinding
    /// "stil" gestorven (router-reboot, slaapstand) en sluiten we haar.
    private func startWatchdog(for ws: URLSessionWebSocketTask) -> Task<Void, Never> {
        let pong = PongClock()
        return Task { [weak ws] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard let ws = ws, !Task.isCancelled else { return }
                if Date().timeIntervalSince(pong.last) > 45 {
                    Log.info("[Server] geen pong meer — verbinding verbreken")
                    ws.cancel(with: .goingAway, reason: nil)
                    return
                }
                ws.sendPing { error in
                    if error == nil { Task { @MainActor in pong.last = Date() } }
                }
            }
        }
    }

    private func handle(_ event: ServerEvent) {
        switch event {
        case let .status(status):
            lastStatus = status
            let (level, message) = StatusLevel.from(status, features: config().features)
            onStatus?(level, message)
        case let .ring(caller):
            Log.info("[Server] deurbel! beller=\(caller)")
            onRing?(caller)
        case .callEnded:
            Log.info("[Server] oproep beëindigd")
            onCallEnded?()
        case let .phoneRing(id, caller, name, lookup):
            Log.info("[Server] telefoon: gesprek \(id)")   // geen nummers in de log
            onPhoneRing?(id, caller, name, lookup)
        case let .phoneCaller(id, matches, error):
            Log.info("[Server] opzoeking gesprek \(id): \(matches.count) treffer(s)\(error.map { ", fout: \($0)" } ?? "")")
            onPhoneCaller?(id, matches, error)
        case let .phoneEnded(id):
            onPhoneEnded?(id)
        case .unknown:
            break
        }
    }

    /// Vraag de server de deur te openen. De server neemt een lopende oproep
    /// aan, schakelt het relais en hangt op (~1.5s, tot 5s extra bij een traag relais).
    func openDoor() async -> OpenResult {
        let cfg = config()
        guard let url = URLTools.apiURL(server: cfg.serverURL, path: "/api/open") else {
            return OpenResult(ok: false, detail: "geen server ingesteld")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("Bearer \(cfg.apiToken)", forHTTPHeaderField: "Authorization")
        let result: OpenResult
        do {
            let (data, response) = try await session.data(for: request)
            result = OpenResult.parse(statusCode: (response as? HTTPURLResponse)?.statusCode,
                                      data: data, error: nil)
        } catch {
            result = OpenResult.parse(statusCode: nil, data: nil, error: error)
        }
        Log.info("[Deur] \(result.ok ? "geopend" : "MISLUKT"): \(result.detail)")
        return result
    }
}
