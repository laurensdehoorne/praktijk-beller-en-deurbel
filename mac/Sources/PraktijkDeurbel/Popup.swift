import AppKit
import DeurbelCore
import SwiftUI

// MARK: - Model

@MainActor
final class PopupModel: ObservableObject {
    enum DoorState { case ready, busy, success, failed }

    @Published var icon = "📞"
    @Published var title = "Iemand aan de deur"
    @Published var subtitle = "Deurbel"
    @Published var image: NSImage?
    @Published var showCountdown = false
    @Published var total = 30
    @Published var secondsLeft = 30
    @Published var door = DoorState.ready

    var onClose: () -> Void = {}
    var onOpenDoor: () -> Void = {}
}

// MARK: - Weergave

struct PopupView: View {
    @ObservedObject var model: PopupModel

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            video
            Divider()
            footer
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .ignoresSafeArea()
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text(model.icon).font(.system(size: 24))
            VStack(alignment: .leading, spacing: 1) {
                Text(model.title).font(.system(size: 15, weight: .bold))
                Text(model.subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 8)
            if model.showCountdown {
                CountdownRing(value: model.secondsLeft, total: model.total)
            }
            Button(action: model.onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .background(Circle().fill(Color.secondary.opacity(0.15)))
            }
            .buttonStyle(.plain)
            .help("Sluiten")
        }
        .padding(.leading, 18)
        .padding(.trailing, 14)
        .padding(.top, 6)   // ruimte voor de (onzichtbare) titelbalk
        .frame(height: 70)
    }

    private var video: some View {
        ZStack {
            Color.black
            if let image = model.image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
            } else {
                Text("📷  Verbinden met camera…")
                    .font(.system(size: 14))
                    .foregroundStyle(Color(white: 0.56))
            }
        }
        .frame(minHeight: 180)
    }

    private var footer: some View {
        GeometryReader { geo in
            HStack(spacing: 10) {
                Button(action: model.onClose) {
                    Text("Sluiten").frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .buttonStyle(PillStyle(color: Color.secondary.opacity(0.18), text: .primary))
                .frame(width: (geo.size.width - 10) / 3)
                .keyboardShortcut(.cancelAction)

                Button(action: model.onOpenDoor) {
                    Text(doorTitle).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .buttonStyle(PillStyle(color: doorColor, text: .white))
                .disabled(model.door == .busy || model.door == .success)
            }
        }
        .padding(16)
        .frame(height: 88)
    }

    private var doorTitle: String {
        switch model.door {
        case .ready: return "🔓  Open deur"
        case .busy: return "⏳  Bezig…"
        case .success: return "✅  Deur open"
        case .failed: return "⚠️  Mislukt — opnieuw"
        }
    }

    private var doorColor: Color {
        switch model.door {
        case .ready: return .blue
        case .busy: return .gray
        case .success: return .green
        case .failed: return .red
        }
    }
}

struct PillStyle: ButtonStyle {
    let color: Color
    let text: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(text)
            .background(RoundedRectangle(cornerRadius: 14).fill(color))
            .opacity(configuration.isPressed ? 0.75 : 1)
            .contentShape(RoundedRectangle(cornerRadius: 14))
    }
}

struct CountdownRing: View {
    let value: Int
    let total: Int

    var body: some View {
        ZStack {
            Circle().stroke(Color.secondary.opacity(0.25), lineWidth: 3)
            Circle()
                .trim(from: 0, to: CGFloat(max(0, value)) / CGFloat(max(1, total)))
                .stroke(Color.blue, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.linear(duration: 1), value: value)
            Text("\(max(0, value))").font(.system(size: 13, weight: .bold)).monospacedDigit()
        }
        .frame(width: 34, height: 34)
        .padding(.trailing, 6)
    }
}

// MARK: - Venster

/// Zwevend paneel dat verschijnt ZONDER de focus te stelen (typen in een ander
/// programma gaat gewoon door), ook boven schermvullende apps en op elke Space.
final class DoorbellPanel: NSPanel {
    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 470),
            styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel, .resizable],
            backing: .buffered, defer: false
        )
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            standardWindowButton(kind)?.isHidden = true
        }
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        minSize = NSSize(width: 360, height: 320)
    }

    // Klikken op een knop mag werken zonder de app te activeren.
    override var canBecomeKey: Bool { true }
}

@MainActor
final class PopupController {
    let model = PopupModel()
    var openDoor: () async -> OpenResult = { OpenResult(ok: false, detail: "niet verbonden") }
    var config: () -> AppConfig = { AppConfig() }

    private let poller = SnapshotPoller()
    private var countdown: Timer?
    private lazy var panel: DoorbellPanel = {
        let p = DoorbellPanel()
        p.contentView = NSHostingView(rootView: PopupView(model: model))
        // Positie/grootte onthouden; de eerste keer centreren.
        if !p.setFrameUsingName("DoorbellPopup") { p.center() }
        p.setFrameAutosaveName("DoorbellPopup")
        return p
    }()

    init() {
        model.onClose = { [weak self] in self?.close() }
        model.onOpenDoor = { [weak self] in self?.openDoorTapped() }
    }

    var isVisible: Bool { panel.isVisible }

    /// Handmatig geopend via de menubalk: live beeld, geen aftelling.
    func showLive() {
        model.icon = "📷"
        model.title = "Live camerabeeld"
        model.subtitle = "Deurbel"
        model.door = .ready
        stopCountdown()
        show()
    }

    func showCall(caller: String) {
        let text = CallText.forCall(caller)
        model.icon = "📞"
        model.title = text.title
        model.subtitle = text.subtitle
        model.door = .ready
        Sound.playDoorbell(name: config().sound)
        show()
        startCountdown(seconds: config().timeout)
    }

    /// De server meldt dat de oproep voorbij is (opgenomen op een ander toestel,
    /// of de bezoeker gaf het op). De popup blijft staan.
    func callEnded() {
        if panel.isVisible && model.showCountdown {
            model.subtitle = "Deurbel · oproep beëindigd"
        }
    }

    func close() {
        stopCountdown()
        poller.stop()
        panel.orderOut(nil)
        model.image = nil
    }

    private func show() {
        if !panel.isVisible { model.image = nil }
        // orderFrontRegardless i.p.v. makeKeyAndOrderFront: geen focus stelen.
        panel.orderFrontRegardless()
        let model = self.model
        poller.start(url: config().cameraSnapshot) { image in model.image = image }
    }

    private func startCountdown(seconds: Int) {
        stopCountdown()
        model.total = seconds
        model.secondsLeft = seconds
        model.showCountdown = true
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)   // ook tijdens menu's/slepen
        countdown = timer
    }

    private func tick() {
        model.secondsLeft -= 1
        if model.secondsLeft <= 0 && model.door != .busy { close() }
    }

    private func stopCountdown() {
        countdown?.invalidate()
        countdown = nil
        model.showCountdown = false
    }

    private func openDoorTapped() {
        guard model.door != .busy else { return }
        model.door = .busy
        Task { @MainActor in
            let result = await openDoor()
            if result.ok {
                model.door = .success
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                if model.door == .success { close() }
            } else {
                // Niet stil sluiten: de deur is NIET open. Opnieuw proberen kan.
                model.door = .failed
                model.subtitle = "Deur niet geopend: \(result.detail)"
            }
        }
    }
}
