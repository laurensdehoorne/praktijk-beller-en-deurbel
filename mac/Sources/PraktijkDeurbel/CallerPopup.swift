import AppKit
import DeurbelCore
import SwiftUI

// MARK: - Model

@MainActor
final class CallerModel: ObservableObject {
    @Published var card = CallerCard(title: "", number: "", status: "", patients: [])
    @Published var ended = false
    @Published var total = 20
    @Published var secondsLeft = 20

    var onClose: () -> Void = {}
}

// MARK: - Weergave

struct CallerView: View {
    @ObservedObject var model: CallerModel

    private var card: CallerCard { model.card }
    private var lookingUp: Bool { card.status.hasPrefix("Opzoeken in") }
    private var failed: Bool { card.status.hasPrefix("Opzoeken mislukt") }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            content
                .padding(.leading, 14)
                .padding(.trailing, 36)
                .padding(.vertical, 11)
                .frame(maxWidth: .infinity, alignment: .leading)

            CountdownLine(value: model.secondsLeft, total: model.total,
                          color: model.ended ? .gray : .accentColor)

            Button(action: model.onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
                    .background(Circle().fill(Color.secondary.opacity(0.15)))
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .help("Sluiten")
            .padding(9)
        }
        .frame(width: 300)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color(nsColor: .windowBackgroundColor))
        // Randloos venster: zelf de afgeronde hoeken en een fijne rand.
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(card.title)
                .font(.system(size: 15, weight: .semibold))
                .lineLimit(2)
                .textSelection(.enabled)

            if !secondLine.isEmpty {
                HStack(spacing: 6) {
                    if lookingUp { ProgressView().controlSize(.mini) }
                    Text(secondLine)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                        .textSelection(.enabled)
                }
            }

            if !card.status.isEmpty && !lookingUp {
                Text(card.status)
                    .font(.system(size: 12))
                    .foregroundStyle(failed ? Color.red : Color.secondary)
                    .lineLimit(2)
                    .padding(.top, 3)
            }

            if card.patients.count == 1, let p = card.patients.first {
                Text(p.appointmentText)
                    .font(.system(size: 12))
                    .fixedSize(horizontal: false, vertical: true)   // lange tekst breekt af
                    .padding(.top, 3)
                AgendaLabelView(patient: p)
                    .padding(.top, 2)
            } else if card.patients.count > 1 {
                patientList.padding(.top, 5)
            }
        }
    }

    /// Nummer (tenzij het al de titel is), "opzoeken…" en "opgenomen", in één regel.
    private var secondLine: String {
        var parts: [String] = []
        if card.number != card.title { parts.append(card.number) }
        if lookingUp { parts.append(card.status) }
        if model.ended { parts.append("opgenomen of ingehaakt") }
        return parts.joined(separator: " · ")
    }

    private var patientList: some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider()
            ForEach(Array(card.patients.enumerated()), id: \.offset) { i, p in
                if i > 0 { Divider() }
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 10) {
                        Text(p.fullName)
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                            .textSelection(.enabled)
                        Spacer(minLength: 4)
                        Text(p.nextAppointment.isEmpty ? "geen afspraak" : p.nextAppointment)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                    AgendaLabelView(patient: p)
                }
                .padding(.vertical, 5)
            }
        }
    }
}

/// Agendalabel van de volgende afspraak: kleurcode uit DentAdmin + naam.
/// Zonder label neemt dit geen plaats in.
struct AgendaLabelView: View {
    let patient: PatientMatch

    var body: some View {
        if let c = patient.labelRGB {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Circle()
                    .fill(Color(red: c.r, green: c.g, blue: c.b))
                    .overlay(Circle().strokeBorder(Color.primary.opacity(0.2), lineWidth: 0.5))
                    .frame(width: 9, height: 9)
                if !patient.label.isEmpty {
                    Text(patient.label)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

// MARK: - Venster

@MainActor
final class CallerPopupController {
    let model = CallerModel()

    /// Ruimte die de deurbel-popup rechtsboven vrijlaat voor de beller-popup
    /// (de beller-popup zelf, ±120–200 pt hoog, plus wat lucht).
    static let reservedHeight: CGFloat = 170
    var config: () -> AppConfig = { AppConfig() }

    private var currentID: Int?
    private var caller = ""
    private var name = ""
    private var dismissed = false
    private var countdown: Timer?
    private let placement = PanelPlacement(key: "CallerPopupPlacement")

    private lazy var panel: DoorbellPanel = {
        let p = DoorbellPanel()
        // Zonder titelbalk: anders houdt het venster een lege strook vrij
        // (boven of onder de inhoud) met de hoogte van die titelbalk.
        p.styleMask = [.borderless, .nonactivatingPanel]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        let host = NSHostingController(rootView: CallerView(model: model))
        host.sizingOptions = [.preferredContentSize]   // venster volgt de inhoud
        p.contentViewController = host
        placement.attach(p)
        return p
    }()

    init() {
        model.onClose = { [weak self] in
            self?.dismissed = true
            self?.close()
        }
    }

    /// Nieuw gesprek: meteen tonen met het nummer; de naam volgt.
    func showRing(id: Int, caller: String, name: String, lookup: Bool) {
        currentID = id
        self.caller = caller
        self.name = name
        dismissed = false
        model.ended = false
        model.card = CallerCard.make(caller: caller, name: name, lookingUp: lookup,
                                     matches: nil, error: nil)
        Sound.playDoorbell(name: config().callerSound, times: 1)
        show()
    }

    func showLookup(id: Int, matches: [PatientMatch], error: String?) {
        // Een traag antwoord van een vorig gesprek mag het huidige niet overschrijven.
        guard id == currentID else { return }
        model.card = CallerCard.make(caller: caller, name: name, lookingUp: false,
                                     matches: error == nil ? matches : nil, error: error)
        // Duurde de opzoeking langer dan de popup, toon het antwoord dan toch.
        if !panel.isVisible && !dismissed { show() }
    }

    /// Opgenomen of ingehaakt: de popup blijft staan (de naam is net tijdens
    /// het gesprek nuttig) tot de tijd om is.
    func ended(id: Int) {
        if id == currentID { model.ended = true }
    }

    func close() {
        countdown?.invalidate()
        countdown = nil
        panel.orderOut(nil)
    }

    private func show() {
        if !panel.isVisible { placement.place(panel) }
        panel.orderFrontRegardless()   // geen focus stelen: typen in DentAdmin gaat door
        let seconds = config().callerTimeout
        model.total = seconds
        model.secondsLeft = seconds
        countdown?.invalidate()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                self.model.secondsLeft -= 1
                if self.model.secondsLeft <= 0 { self.close() }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        countdown = timer
    }
}
