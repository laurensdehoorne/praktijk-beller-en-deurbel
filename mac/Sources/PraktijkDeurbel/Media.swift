import AppKit
import DeurbelCore

private struct CameraError: LocalizedError {
    let status: Int
    var errorDescription: String? { "camera gaf geen beeld (HTTP \(status))" }
}

/// Haalt herhaaldelijk de JPEG-snapshot van de deurbelcamera op (~2-3 fps).
@MainActor
final class SnapshotPoller {
    private var task: Task<Void, Never>?
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 5
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }()

    func start(url base: String, onFrame: @escaping (NSImage) -> Void) {
        stop()
        task = Task { [session] in
            var lastErrorLog = Date.distantPast
            while !Task.isCancelled {
                guard let url = URLTools.cacheBusted(base) else { return }
                do {
                    let (data, response) = try await session.data(from: url)
                    if Task.isCancelled { return }
                    guard let image = NSImage(data: data) else {
                        // Bv. een foutpagina: loggen en rustig opnieuw proberen.
                        throw CameraError(status: (response as? HTTPURLResponse)?.statusCode ?? 0)
                    }
                    onFrame(image)
                    try? await Task.sleep(nanoseconds: 50_000_000)
                } catch {
                    if Task.isCancelled { return }
                    // Niet elke seconde loggen als de camera even weg is.
                    if Date().timeIntervalSince(lastErrorLog) > 30 {
                        Log.info("[Camera] snapshot mislukt: \(error.localizedDescription)")
                        lastErrorLog = Date()
                    }
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }
}

/// Deurbelgeluid: twee keer na elkaar (duidelijke "ding-dong").
@MainActor
enum Sound {
    static let systemSounds = [
        "Basso", "Blow", "Bottle", "Frog", "Funk", "Glass", "Hero",
        "Morse", "Ping", "Pop", "Purr", "Sosumi", "Submarine", "Tink",
    ]
    private static var playing: [NSSound] = []   // referentie houden tijdens afspelen

    /// Eigen bestand via DEURBEL_SOUND wint van het gekozen systeemgeluid
    /// (enkel voor de deurbel; de beller gebruikt altijd het systeemgeluid).
    static func playDoorbell(name: String, times: Int = 2) {
        let custom = times == 2 ? ProcessInfo.processInfo.environment["DEURBEL_SOUND"] ?? "" : ""
        func make() -> NSSound? {
            if !custom.isEmpty, FileManager.default.fileExists(atPath: custom) {
                return NSSound(contentsOfFile: custom, byReference: true)
            }
            return NSSound(named: NSSound.Name(name))?.copy() as? NSSound
        }
        let sounds = (0..<max(1, times)).compactMap { _ in make() }
        guard let first = sounds.first else {
            Log.info("[Geluid] geluid \(name) niet gevonden")
            return
        }
        sounds.forEach { $0.volume = 1.0 }
        playing = sounds
        first.play()
        var delay = first.duration + 0.05
        for s in sounds.dropFirst() {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { s.play() }
            delay += s.duration + 0.05
        }
    }
}
