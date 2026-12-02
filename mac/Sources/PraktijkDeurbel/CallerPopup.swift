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

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Text("☎️").font(.system(size: 24))
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.card.title)
                        .font(.system(size: 17, weight: .bold))
                        .lineLimit(2)
                        .textSelection(.enabled)
                    Text(numberLine)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Spacer(minLength: 8)
                CountdownRing(value: model.secondsLeft, total: model.total)
                Button(action: model.onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(Color.secondary.opacity(0.15)))
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .help("Sluiten")
            }

            if !model.card.status.isEmpty {
                HStack(spacing: 6) {
                    if model.card.status.hasPrefix("Opzoeken in") {
                        ProgressView().controlSize(.small)
                    }
                    Text(model.card.status)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }

            if model.card.patients.count == 1, let p = model.card.patients.first {
                Text(p.appointmentText).font(.system(size: 13))
            } else if model.card.patients.count > 1 {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(model.card.patients.enumerated()), id: \.offset) { _, p in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(p.fullName).font(.system(size: 13, weight: .semibold))
                            Text(p.appointmentText)
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 16)
        .frame(width: 400, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var numberLine: String {
        let base = "Telefoon · \(model.card.number)"
        return model.ended ? base + " · opgenomen of ingehaakt" : base
    }
}

// MARK: - Venster

@MainActor
final class CallerPopupController {
    let model = CallerModel()
    var config: () -> AppConfig = { AppConfig() }

    private var currentID: Int?
    private var caller = ""
    private var name = ""
    private var dismissed = false
    private var countdown: Timer?

    private lazy var panel: DoorbellPanel = {
        let p = DoorbellPanel()
        p.styleMask.remove(.resizable)
        let host = NSHostingController(rootView: CallerView(model: model))
        host.sizingOptions = [.preferredContentSize]   // venster volgt de inhoud
        p.contentViewController = host
        if !p.setFrameUsingName("CallerPopup") { placeTopRight(p) }
        p.setFrameAutosaveName("CallerPopup")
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

    private func placeTopRight(_ p: NSPanel) {
        guard let screen = NSScreen.main?.visibleFrame else { p.center(); return }
        let size = p.frame.size
        p.setFrameOrigin(NSPoint(x: screen.maxX - size.width - 20,
                                 y: screen.maxY - max(size.height, 160) - 20))
    }
}
