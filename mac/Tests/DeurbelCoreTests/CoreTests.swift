import Foundation
import Testing
@testable import DeurbelCore

@Suite struct URLToolsTests {
    @Test func normalize() {
        #expect(URLTools.normalize(" 192.168.86.20:8099/ ") == "http://192.168.86.20:8099")
        #expect(URLTools.normalize("https://deurbel.lan//") == "https://deurbel.lan")
        #expect(URLTools.normalize("") == "")
    }

    @Test func eventsURL() {
        #expect(URLTools.eventsURL(server: "10.0.0.5:8099")?.absoluteString == "ws://10.0.0.5:8099/api/events")
        #expect(URLTools.eventsURL(server: "https://x.lan/")?.absoluteString == "wss://x.lan/api/events")
        #expect(URLTools.eventsURL(server: "  ") == nil)
    }

    @Test func apiURL() {
        #expect(URLTools.apiURL(server: "x:8099/", path: "/api/open")?.absoluteString == "http://x:8099/api/open")
    }

    @Test func cacheBusted() {
        let t = Date(timeIntervalSince1970: 1.5)
        #expect(URLTools.cacheBusted("http://cam/video.jpg", now: t)?.absoluteString == "http://cam/video.jpg?seq=1500")
        #expect(URLTools.cacheBusted("http://cam/v.jpg?a=1", now: t)?.absoluteString == "http://cam/v.jpg?a=1&seq=1500")
        #expect(URLTools.cacheBusted("") == nil)
    }
}

@Suite struct ServerEventTests {
    @Test func parsesKnownMessages() {
        #expect(ServerEvent.parse(#"{"type":"ring","caller":"04"}"#) == .ring(caller: "04"))
        #expect(ServerEvent.parse(#"{"type":"call_ended","caller":"04"}"#) == .callEnded)
        #expect(ServerEvent.parse(#"{"type":"status","sip_registered":true,"sip_status":"200 OK","ringing":null}"#)
                == .status(ServerStatus(sipRegistered: true, sipStatus: "200 OK")))
    }

    @Test func parsesPhoneMessages() {
        #expect(ServerEvent.parse(#"{"type":"phone_ring","id":3,"caller":"0478123456","name":"Jan","lookup":true}"#)
                == .phoneRing(id: 3, caller: "0478123456", name: "Jan", lookup: true))
        let caller = ServerEvent.parse(#"{"type":"phone_caller","id":3,"caller":"0478","matches":[{"naam":"Peeters","voornaam":"Jan","next_appointment":"wo 09/12 09:30"}],"error":null}"#)
        #expect(caller == .phoneCaller(id: 3, matches: [PatientMatch(naam: "Peeters", voornaam: "Jan",
                                                                     nextAppointment: "wo 09/12 09:30")],
                                       error: nil))
        #expect(ServerEvent.parse(#"{"type":"phone_ended","id":3}"#) == .phoneEnded(id: 3))
    }

    @Test func toleratesJunk() {
        #expect(ServerEvent.parse("geen json") == .unknown)
        #expect(ServerEvent.parse(#"{"type":"iets-nieuws"}"#) == .unknown)
        #expect(ServerEvent.parse(#"{"type":"ring"}"#) == .ring(caller: ""))
    }

    @Test func statusLevel() {
        let both = Features(doorbell: true, caller: true)
        let door = Features(doorbell: true, caller: false)
        let up = ServerStatus(sipRegistered: true, phoneEnabled: true, phoneRegistered: true)
        #expect(StatusLevel.from(up, features: both).0 == .ok)

        let (level, text) = StatusLevel.from(ServerStatus(sipStatus: "408 Timeout"), features: door)
        #expect(level == .warn)
        #expect(text.contains("408 Timeout"))

        // Beller-toestel plat: enkel een probleem op Macs die de beller gebruiken.
        let phoneDown = ServerStatus(sipRegistered: true, phoneEnabled: true, phoneStatus: "403")
        #expect(StatusLevel.from(phoneDown, features: door).0 == .ok)
        #expect(StatusLevel.from(phoneDown, features: both).0 == .warn)
        #expect(StatusLevel.from(ServerStatus(sipRegistered: true), features: both).1.contains("SIP2_USER"))
    }
}

@Suite struct CallerCardTests {
    let jan = PatientMatch(naam: "Peeters", voornaam: "Jan", nextAppointment: "wo 09/12 09:30 — Controle")

    @Test func lookingUpShowsNumber() {
        let c = CallerCard.make(caller: "0478123456", name: "", lookingUp: true, matches: nil, error: nil)
        #expect(c.title == "0478123456")
        #expect(c.status.contains("Opzoeken"))
    }

    @Test func oneMatch() {
        let c = CallerCard.make(caller: "0478123456", name: "", lookingUp: false, matches: [jan], error: nil)
        #expect(c.title == "Jan Peeters")
        #expect(c.patients.first?.appointmentText == "Volgende afspraak: wo 09/12 09:30 — Controle")
    }

    @Test func noMatchOrError() {
        #expect(CallerCard.make(caller: "0478", name: "", lookingUp: false, matches: [], error: nil).title
                == "Onbekende beller")
        // 3CX-naam blijft zichtbaar als DentAdmin niets vindt of faalt.
        #expect(CallerCard.make(caller: "0478", name: "Lab Gent", lookingUp: false, matches: [], error: nil).title
                == "Lab Gent")
        let e = CallerCard.make(caller: "0478", name: "", lookingUp: false, matches: nil, error: "DentAdmin antwoordt niet")
        #expect(e.title == "0478" && e.status.contains("antwoordt niet"))
    }

    @Test func severalMatches() {
        let anna = PatientMatch(naam: "Peeters", voornaam: "Anna", nextAppointment: "")
        let c = CallerCard.make(caller: "0478", name: "", lookingUp: false, matches: [jan, anna], error: nil)
        #expect(c.title == "2 patiënten")
        #expect(c.patients[1].appointmentText == "Geen toekomstige afspraak")
    }

    @Test func notificationBody() {
        let one = CallerCard.make(caller: "0478", name: "", lookingUp: false, matches: [jan], error: nil)
        #expect(one.notificationBody == "Volgende afspraak: wo 09/12 09:30 — Controle")
        let anna = PatientMatch(naam: "Peeters", voornaam: "Anna", nextAppointment: "")
        let two = CallerCard.make(caller: "0478", name: "", lookingUp: false, matches: [jan, anna], error: nil)
        #expect(two.notificationBody == "Jan Peeters — wo 09/12 09:30 — Controle\nAnna Peeters")
        let none = CallerCard.make(caller: "0478", name: "", lookingUp: false, matches: [], error: nil)
        #expect(none.notificationBody == "Geen patiënt gevonden")
    }
}

@Suite struct OpenResultTests {
    @Test func success() {
        let data = #"{"ok": true, "detail": "relais HTTP 200", "had_call": true}"#.data(using: .utf8)
        #expect(OpenResult.parse(statusCode: 200, data: data, error: nil) == OpenResult(ok: true, detail: "relais HTTP 200"))
    }

    @Test func relayFailure() {
        let data = #"{"ok": false, "detail": "relais gaf HTTP 500"}"#.data(using: .utf8)
        #expect(OpenResult.parse(statusCode: 502, data: data, error: nil) == OpenResult(ok: false, detail: "relais gaf HTTP 500"))
    }

    @Test func unauthorizedAndOddBodies() {
        #expect(OpenResult.parse(statusCode: 401, data: Data("401".utf8), error: nil).detail == "token geweigerd")
        #expect(OpenResult.parse(statusCode: 500, data: Data("<html>".utf8), error: nil) == OpenResult(ok: false, detail: "server gaf HTTP 500"))
        // 200 zonder "ok": true telt niet als gelukt
        #expect(OpenResult.parse(statusCode: 200, data: Data("{}".utf8), error: nil).ok == false)
    }

    @Test func networkError() {
        let r = OpenResult.parse(statusCode: nil, data: nil, error: URLError(.cannotConnectToHost))
        #expect(r.ok == false)
        #expect(r.detail.hasPrefix("server onbereikbaar"))
    }
}

@Suite struct TextAndKeychainTests {
    @Test func callText() {
        #expect(CallText.forCall("04").title == "Oproep van 04")
        #expect(CallText.forCall("").title == "Iemand aan de deur")
        #expect(CallText.forCall("test").title == "Testoproep")
    }

    @Test func keychainQuoting() {
        #expect(KeychainCommand.quote(#"ab"c\d"#) == #""ab\"c\\d""#)
        let line = KeychainCommand.addLine(service: "S", account: "a", label: "L", password: "p w")
        #expect(line == #"add-generic-password -U -s "S" -a "a" -l "L" -T /usr/bin/security -w "p w""# + "\n")
    }
}


@Test func patientMatchLabelColor() {
    let p = PatientMatch(naam: "P", voornaam: "J", nextAppointment: "wo 09:30",
                         labelColor: "#6be941", label: "Nog bevestigen")
    let c = p.labelRGB
    #expect(c != nil)
    #expect(abs((c?.r ?? 0) - 0x6b / 255.0) < 0.001)
    #expect(PatientMatch(naam: "P", voornaam: "J", nextAppointment: "x").labelRGB == nil)
    // geen afspraak -> geen label tonen
    #expect(PatientMatch(naam: "P", voornaam: "J", nextAppointment: "",
                         labelColor: "#6be941", label: "x").labelRGB == nil)
    #expect(PatientMatch(naam: "P", voornaam: "J", nextAppointment: "x",
                         labelColor: "rood").labelRGB == nil)
}

@Test func phoneCallerParsesLabel() {
    let json = ##"{"type":"phone_caller","id":3,"matches":[{"naam":"P","voornaam":"J","next_appointment":"wo 09:30","label_color":"#6be941","label":"Nog bevestigen"}],"error":null}"##
    guard case let .phoneCaller(_, matches, _) = ServerEvent.parse(json) else {
        Issue.record("geen phoneCaller"); return
    }
    #expect(matches[0].label == "Nog bevestigen")
    #expect(matches[0].labelColor == "#6be941")
}

@Test func notificationShowsLabelPerPatient() {
    let card = CallerCard(title: "2 patiënten", number: "0478", status: "", patients: [
        PatientMatch(naam: "P", voornaam: "J", nextAppointment: "wo 09:30",
                     labelColor: "#6be941", label: "Nog bevestigen"),
        PatientMatch(naam: "P", voornaam: "A", nextAppointment: "do 10:00"),
        PatientMatch(naam: "P", voornaam: "B", nextAppointment: "", label: "x"),
    ])
    let lines = card.notificationBody.split(separator: "\n")
    #expect(lines.count == 3)
    #expect(lines[0].hasSuffix("wo 09:30 (Nog bevestigen)"))
    #expect(lines[1].hasSuffix("do 10:00"))
    #expect(!lines[2].contains("x"))
}
