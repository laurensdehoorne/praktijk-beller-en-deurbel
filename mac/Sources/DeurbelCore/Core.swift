import Foundation

// MARK: - URL's

public enum URLTools {
    /// "192.168.86.20:8099/" -> "http://192.168.86.20:8099" (geen dubbele /).
    public static func normalize(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        if !s.isEmpty && !s.contains("://") { s = "http://" + s }
        return s
    }

    /// WebSocket-adres voor de meldingen: http -> ws, https -> wss.
    public static func eventsURL(server: String) -> URL? {
        var s = normalize(server)
        guard !s.isEmpty else { return nil }
        if s.hasPrefix("https://") {
            s = "wss://" + s.dropFirst("https://".count)
        } else if s.hasPrefix("http://") {
            s = "ws://" + s.dropFirst("http://".count)
        }
        return URL(string: s + "/api/events")
    }

    public static func apiURL(server: String, path: String) -> URL? {
        let s = normalize(server)
        guard !s.isEmpty else { return nil }
        return URL(string: s + path)
    }

    /// Snapshot-URL met cache-buster, zodat geen proxy een oud frame geeft.
    public static func cacheBusted(_ base: String, now: Date = Date()) -> URL? {
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let ms = Int64(now.timeIntervalSince1970 * 1000)
        let sep = trimmed.contains("?") ? "&" : "?"
        return URL(string: "\(trimmed)\(sep)seq=\(ms)")
    }
}

// MARK: - Meldingen van de server
//
// Publieke waardetypes zijn expliciet Sendable: over modulegrenzen leidt
// Swift dat niet af (oudere compilers weigeren ze dan tussen actors).

public struct ServerStatus: Equatable, Sendable {
    public var sipRegistered = false
    public var sipStatus = ""
    public var phoneEnabled = false
    public var phoneRegistered = false
    public var phoneStatus = ""
    public var lookupEnabled = false

    public init(sipRegistered: Bool = false, sipStatus: String = "",
                phoneEnabled: Bool = false, phoneRegistered: Bool = false,
                phoneStatus: String = "", lookupEnabled: Bool = false) {
        self.sipRegistered = sipRegistered
        self.sipStatus = sipStatus
        self.phoneEnabled = phoneEnabled
        self.phoneRegistered = phoneRegistered
        self.phoneStatus = phoneStatus
        self.lookupEnabled = lookupEnabled
    }
}

public struct PatientMatch: Equatable, Sendable {
    public var naam: String
    public var voornaam: String
    public var nextAppointment: String   // al opgemaakt door de server, of leeg
    public var labelColor: String        // agendalabel van die afspraak: "#rrggbb", of leeg
    public var label: String             // naam van dat label, of leeg

    public init(naam: String, voornaam: String, nextAppointment: String,
                labelColor: String = "", label: String = "") {
        self.naam = naam
        self.voornaam = voornaam
        self.nextAppointment = nextAppointment
        self.labelColor = labelColor
        self.label = label
    }

    /// RGB (0...1) van de labelkleur; nil zonder (geldig) label.
    public var labelRGB: (r: Double, g: Double, b: Double)? {
        guard !nextAppointment.isEmpty, labelColor.hasPrefix("#"), labelColor.count == 7,
              let v = UInt32(labelColor.dropFirst(), radix: 16) else { return nil }
        return (Double((v >> 16) & 0xFF) / 255, Double((v >> 8) & 0xFF) / 255,
                Double(v & 0xFF) / 255)
    }

    public var fullName: String {
        let n = "\(voornaam) \(naam)".trimmingCharacters(in: .whitespaces)
        return n.isEmpty ? "Patiënt" : n
    }

    public var appointmentText: String {
        nextAppointment.isEmpty ? "Geen toekomstige afspraak"
                                : "Volgende afspraak: \(nextAppointment)"
    }
}

public enum ServerEvent: Equatable, Sendable {
    case status(ServerStatus)
    case ring(caller: String)
    case callEnded
    case phoneRing(id: Int, caller: String, name: String, lookup: Bool)
    case phoneCaller(id: Int, matches: [PatientMatch], error: String?)
    case phoneEnded(id: Int)
    case unknown

    public static func parse(_ text: String) -> ServerEvent {
        guard let data = text.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return .unknown }
        let id = obj["id"] as? Int ?? 0
        switch obj["type"] as? String {
        case "status":
            return .status(ServerStatus(
                sipRegistered: obj["sip_registered"] as? Bool ?? false,
                sipStatus: obj["sip_status"] as? String ?? "",
                phoneEnabled: obj["phone_enabled"] as? Bool ?? false,
                phoneRegistered: obj["phone_registered"] as? Bool ?? false,
                phoneStatus: obj["phone_status"] as? String ?? "",
                lookupEnabled: obj["lookup_enabled"] as? Bool ?? false))
        case "ring":
            return .ring(caller: obj["caller"] as? String ?? "")
        case "call_ended":
            return .callEnded
        case "phone_ring":
            return .phoneRing(id: id, caller: obj["caller"] as? String ?? "",
                              name: obj["name"] as? String ?? "",
                              lookup: obj["lookup"] as? Bool ?? false)
        case "phone_caller":
            let raw = obj["matches"] as? [[String: Any]] ?? []
            let matches = raw.map {
                PatientMatch(naam: $0["naam"] as? String ?? "",
                             voornaam: $0["voornaam"] as? String ?? "",
                             nextAppointment: $0["next_appointment"] as? String ?? "",
                             labelColor: $0["label_color"] as? String ?? "",
                             label: $0["label"] as? String ?? "")
            }
            return .phoneCaller(id: id, matches: matches, error: obj["error"] as? String)
        case "phone_ended":
            return .phoneEnded(id: id)
        default:
            return .unknown
        }
    }
}

/// Welke functies deze Mac gebruikt (per Mac in te stellen).
public struct Features: Equatable, Sendable {
    public var doorbell: Bool
    public var caller: Bool

    public init(doorbell: Bool, caller: Bool) {
        self.doorbell = doorbell
        self.caller = caller
    }
}

public enum StatusLevel: String, Sendable {
    case connecting   // grijs
    case ok           // groen: server verbonden en wat deze Mac gebruikt werkt
    case warn         // oranje: server verbonden, maar een toestel niet geregistreerd
    case offline      // rood: server onbereikbaar of token geweigerd

    public static func from(_ s: ServerStatus, features: Features) -> (StatusLevel, String) {
        var problems: [String] = []
        if features.doorbell && !s.sipRegistered {
            problems.append("deurbel-toestel niet geregistreerd (\(s.sipStatus.isEmpty ? "onbekend" : s.sipStatus))")
        }
        if features.caller {
            if !s.phoneEnabled {
                problems.append("beller staat uit op de server (SIP2_USER)")
            } else if !s.phoneRegistered {
                problems.append("beller-toestel niet geregistreerd (\(s.phoneStatus.isEmpty ? "onbekend" : s.phoneStatus))")
            }
        }
        if !problems.isEmpty {
            return (.warn, "Server bereikbaar, maar " + problems.joined(separator: "; "))
        }
        let active = [features.doorbell ? "deurbel" : nil, features.caller ? "beller" : nil]
            .compactMap { $0 }
        if active.isEmpty { return (.ok, "Verbonden — deurbel en beller staan uit op deze Mac") }
        return (.ok, "Verbonden — " + active.joined(separator: " en ") + " actief")
    }
}

// MARK: - Bellerkaart

public struct CallerCard: Equatable, Sendable {
    public var title: String
    public var number: String
    public var status: String          // "Opzoeken…", foutmelding, of leeg
    public var patients: [PatientMatch]

    public init(title: String, number: String, status: String, patients: [PatientMatch]) {
        self.title = title
        self.number = number
        self.status = status
        self.patients = patients
    }

    /// Tekst onder titel en nummer in een macOS-melding.
    public var notificationBody: String {
        var lines: [String] = []
        if !status.isEmpty { lines.append(status) }
        if patients.count == 1 {
            lines.append(patients[0].appointmentText)
            if !patients[0].label.isEmpty, !patients[0].nextAppointment.isEmpty {
                lines.append(patients[0].label)
            }
        } else if patients.count > 1 {
            lines += patients.map { p in
                guard !p.nextAppointment.isEmpty else { return p.fullName }
                let line = "\(p.fullName) — \(p.nextAppointment)"
                return p.label.isEmpty ? line : "\(line) (\(p.label))"
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Wat de popup toont voor een telefoongesprek.
    ///  - `lookingUp`: de server zoekt nog in DentAdmin
    ///  - `matches == nil`: geen opzoeking (DentAdmin niet ingesteld of intern nummer)
    public static func make(caller: String, name: String, lookingUp: Bool,
                            matches: [PatientMatch]?, error: String?) -> CallerCard {
        let number = caller.isEmpty ? "Onbekend nummer" : caller
        let fallback = name.isEmpty ? number : name
        if lookingUp {
            return CallerCard(title: fallback, number: number, status: "Opzoeken in DentAdmin…", patients: [])
        }
        if let error = error {
            return CallerCard(title: fallback, number: number, status: "Opzoeken mislukt: \(error)", patients: [])
        }
        guard let matches = matches else {
            return CallerCard(title: fallback, number: number, status: "", patients: [])
        }
        switch matches.count {
        case 0:
            return CallerCard(title: name.isEmpty ? "Onbekende beller" : name, number: number,
                              status: "Geen patiënt gevonden", patients: [])
        case 1:
            return CallerCard(title: matches[0].fullName, number: number, status: "", patients: matches)
        default:
            return CallerCard(title: "\(matches.count) patiënten", number: number,
                              status: "", patients: matches)
        }
    }
}

// MARK: - Antwoord op "Open deur"

public struct OpenResult: Equatable, Sendable {
    public let ok: Bool
    public let detail: String

    public init(ok: Bool, detail: String) {
        self.ok = ok
        self.detail = detail
    }

    public static func parse(statusCode: Int?, data: Data?, error: Error?) -> OpenResult {
        if let error = error {
            return OpenResult(ok: false, detail: "server onbereikbaar (\(error.localizedDescription))")
        }
        let code = statusCode ?? 0
        if code == 401 { return OpenResult(ok: false, detail: "token geweigerd") }
        let obj = data.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]
        let ok = (200..<300).contains(code) && (obj["ok"] as? Bool ?? false)
        let detail = obj["detail"] as? String ?? (ok ? "" : "server gaf HTTP \(code)")
        return OpenResult(ok: ok, detail: detail)
    }
}

// MARK: - Teksten in de popup

public enum CallText {
    /// Titel + ondertitel voor een oproep van `caller` ("test" = testoproep).
    public static func forCall(_ caller: String) -> (title: String, subtitle: String) {
        if caller == "test" {
            return ("Testoproep", "Deurbel · test vanaf de server")
        }
        return (caller.isEmpty ? "Iemand aan de deur" : "Oproep van \(caller)",
                "Deurbel · nu")
    }
}

// MARK: - Keychain via de `security`-CLI

public enum KeychainCommand {
    /// Een argument voor `security -i` (interactieve modus, leest opdrachten
    /// van stdin): zo komt het token niet in de proceslijst (argv) terecht.
    public static func quote(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    public static func addLine(service: String, account: String, label: String, password: String) -> String {
        [
            "add-generic-password", "-U",
            "-s", quote(service), "-a", quote(account), "-l", quote(label),
            // Enkel /usr/bin/security krijgt toegang: zo vraagt macOS niets
            // na een app-update (de app leest het token via dezelfde CLI).
            "-T", "/usr/bin/security",
            "-w", quote(password),
        ].joined(separator: " ") + "\n"
    }
}
