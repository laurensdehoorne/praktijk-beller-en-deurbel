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

/// Compact: het camerabeeld is de popup. Eén strook eronder met titel en de
/// knop; de aftelling is een lijn die over de bovenrand van het beeld leegloopt.
struct PopupView: View {
    @ObservedObject var model: PopupModel

    var body: some View {
        VStack(spacing: 0) {
            video
            bar
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .ignoresSafeArea()
    }

    private var video: some View {
        ZStack(alignment: .topTrailing) {
            Color.black
            if let image = model.image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Text("Verbinden met camera…")
                    .font(.system(size: 13))
                    .foregroundStyle(Color(white: 0.56))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if model.showCountdown && (model.door == .ready || model.door == .busy) {
                CountdownLine(value: model.secondsLeft, total: model.total,
                              color: model.door == .busy ? .gray : .accentColor)
            }
            Button(action: model.onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(Color.black.opacity(0.5)))
            }
            .buttonStyle(.plain)
            .help("Sluiten")
            .padding(8)
        }
        .frame(minHeight: 150)
    }

    private var bar: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(titleText)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Text(subtitleText)
                    .font(.system(size: 11))
                    .foregroundStyle(model.door == .failed ? Color.red : Color.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 4)
            Button(action: model.onOpenDoor) {
                Label(doorTitle, systemImage: doorSymbol)
                    .labelStyle(DoorLabelStyle(showIcon: model.door != .busy))
            }
            .buttonStyle(DoorButtonStyle(color: doorColor))
            .disabled(model.door == .busy || model.door == .success)
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .frame(height: 48)
    }

    private var titleText: String {
        model.door == .failed ? "Deur niet geopend" : model.title
    }

    private var subtitleText: String {
        switch model.door {
        case .busy: return "Deur wordt geopend…"
        case .success: return "Sluit vanzelf"
        case .failed: return model.subtitle
        case .ready:
            guard model.showCountdown else { return model.subtitle }
            return "\(model.subtitle) · sluit over \(max(0, model.secondsLeft)) s"
        }
    }

    private var doorTitle: String {
        switch model.door {
        case .ready: return "Open deur"
        case .busy: return "Bezig…"
        case .success: return "Deur open"
        case .failed: return "Opnieuw"
        }
    }

    private var doorSymbol: String {
        switch model.door {
        case .ready, .busy: return "door.left.hand.open"
        case .success: return "checkmark"
        case .failed: return "arrow.clockwise"
        }
    }

    private var doorColor: Color {
        switch model.door {
        case .ready: return .accentColor
        case .busy: return .gray
        case .success: return .green
        case .failed: return .red
        }
    }
}

struct DoorLabelStyle: LabelStyle {
    let showIcon: Bool
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            if showIcon { configuration.icon }
            configuration.title
        }
    }
}

struct DoorButtonStyle: ButtonStyle {
    let color: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .frame(height: 32)
            .background(RoundedRectangle(cornerRadius: 8).fill(color))
            .opacity(configuration.isPressed ? 0.75 : 1)
            .contentShape(RoundedRectangle(cornerRadius: 8))
    }
}

/// Aftelling als dunne lijn over de bovenrand van het camerabeeld.
struct CountdownLine: View {
    let value: Int
    let total: Int
    let color: Color

    var body: some View {
        GeometryReader { geo in
            Rectangle()
                .fill(color)
                .frame(width: geo.size.width * CGFloat(max(0, value)) / CGFloat(max(1, total)),
                       height: 3)
                .animation(.linear(duration: 1), value: value)
        }
        .frame(height: 3)
        .frame(maxHeight: .infinity, alignment: .top)
        .allowsHitTesting(false)
    }
}

// MARK: - Venster

/// Zwevend paneel dat verschijnt ZONDER de focus te stelen (typen in een ander
/// programma gaat gewoon door), ook boven schermvullende apps en op elke Space.
final class DoorbellPanel: NSPanel {
    init(size: NSSize = NSSize(width: 320, height: 290)) {
        super.init(
            contentRect: NSRect(origin: .zero, size: size),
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
        minSize = NSSize(width: 280, height: 250)
        // Een klik op een knop maakt het paneel NIET het sleutelvenster:
        // toetsaanslagen blijven naar het programma gaan waarin je typt. Enkel
        // wie bewust tekst selecteert (bv. het nummer in de beller-popup)
        // geeft het paneel even het toetsenbord.
        becomesKeyOnlyIfNeeded = true
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Waar een paneel verschijnt. Standaard rechtsboven; pas als de gebruiker
/// het zelf versleept of vergroot, wordt die plek onthouden (als afstand tot
/// de rechter- en bovenrand, zodat het ook klopt als het paneel van hoogte
/// verandert of de schermindeling wijzigt). Bewust geen frame-autosave van
/// AppKit: die bewaart ook verschuivingen die de gebruiker niet deed.
@MainActor
final class PanelPlacement: NSObject, NSWindowDelegate {
    private let key: String
    private let defaultTop: CGFloat
    private let margin: CGFloat = 20
    private var userMoving = false
    private var placing = false

    /// `defaultTop`: extra afstand tot de bovenrand bij de standaardplek.
    init(key: String, defaultTop: CGFloat = 0) {
        self.key = key
        self.defaultTop = defaultTop
    }

    private var saved: [String: Double]? {
        get { UserDefaults.standard.dictionary(forKey: key) as? [String: Double] }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    func attach(_ panel: NSPanel) {
        panel.delegate = self
        if let s = saved, let w = s["width"], let h = s["height"], panel.styleMask.contains(.resizable) {
            panel.setContentSize(NSSize(width: w, height: h))
        }
    }

    /// Op de onthouden of standaardplek zetten, met de bovenkant als anker.
    func place(_ panel: NSWindow) {
        guard let screen = (panel.screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame else { return }
        let size = panel.frame.size
        let right = saved?["right"].map { CGFloat($0) } ?? margin
        let top = saved?["top"].map { CGFloat($0) } ?? (margin + defaultTop)
        var x = screen.maxX - right - size.width
        var y = screen.maxY - top - size.height
        x = min(max(x, screen.minX), screen.maxX - size.width)
        y = min(max(y, screen.minY), screen.maxY - size.height)
        placing = true
        panel.setFrameOrigin(NSPoint(x: x, y: y))
        placing = false
    }

    private func remember(_ window: NSWindow) {
        guard let screen = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        var s: [String: Double] = [
            "right": Double(screen.maxX - window.frame.maxX),
            "top": Double(screen.maxY - window.frame.maxY),
        ]
        if window.styleMask.contains(.resizable) {
            let content = window.contentRect(forFrameRect: window.frame).size
            s["width"] = Double(content.width)
            s["height"] = Double(content.height)
        }
        saved = s
    }

    // Alleen door de gebruiker: windowWillMove komt enkel bij slepen.
    func windowWillMove(_ notification: Notification) { userMoving = true }

    func windowDidMove(_ notification: Notification) {
        guard let w = notification.object as? NSWindow, userMoving, !placing else { return }
        remember(w)
        if NSEvent.pressedMouseButtons == 0 { userMoving = false }
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        if let w = notification.object as? NSWindow { remember(w) }
    }

    /// De inhoud werd hoger of lager (beller-popup): bovenkant op zijn plek houden.
    func windowDidResize(_ notification: Notification) {
        guard let w = notification.object as? NSWindow, !w.inLiveResize, !userMoving else { return }
        place(w)
        w.invalidateShadow()   // schaduw volgt de nieuwe vorm (randloos paneel)
    }
}

/// Knoppen moeten op de eerste klik reageren, ook al is het paneel niet het
/// sleutelvenster en de app niet actief.
final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
final class PopupController {
    let model = PopupModel()
    var openDoor: () async -> OpenResult = { OpenResult(ok: false, detail: "niet verbonden") }
    var config: () -> AppConfig = { AppConfig() }

    private let poller = SnapshotPoller()
    private var countdown: Timer?
    // Standaard rechtsboven, onder de plek van de beller-popup.
    private let placement = PanelPlacement(key: "DoorbellPopupPlacement",
                                           defaultTop: CallerPopupController.reservedHeight)
    private lazy var panel: DoorbellPanel = {
        let p = DoorbellPanel()
        p.contentView = FirstClickHostingView(rootView: PopupView(model: model))
        placement.attach(p)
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
        if !panel.isVisible { placement.place(panel) }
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
                // Ook de aftelling stoppen, anders sluit die de popup alsnog.
                stopCountdown()
                model.door = .failed
                model.subtitle = result.detail
            }
        }
    }
}
