import AppKit
import DeurbelCore

/// Zelf-update via GitHub Releases.
///
/// Kijkt bij het opstarten en daarna ±1×/dag naar de nieuwste release. Is die
/// nieuwer, dan verschijnt er een menu-item; pas na een klik wordt de zip
/// gedownload, uitgepakt, gecontroleerd en de app-bundel op dezelfde plek
/// atomair verwisseld. Een klein hulpscript start de app daarna opnieuw.
///
/// Bewust geen Sparkle: zie "Updates" in de README.
@MainActor
final class Updater {
    enum State: Equatable {
        case idle
        case checking
        case available(ReleaseInfo)
        case installing(ReleaseInfo, String)   // tekst voor in het menu
    }

    private(set) var state: State = .idle { didSet { onChange?() } }
    var onChange: (() -> Void)?
    /// false zolang de deurbel-popup open is: dan niet herstarten.
    var canRestartNow: () -> Bool = { true }

    let currentVersion: String
    /// "owner/repo" uit Info.plist (gezet door build_app.sh uit `git remote`).
    let repository: String?

    private var lastCheck: Date?
    private var timer: Timer?

    init(bundle: Bundle = .main) {
        currentVersion = bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        let repo = bundle.infoDictionary?["PraktijkUpdateRepository"] as? String ?? ""
        repository = UpdatePolicy.isValidRepository(repo) ? repo : nil
    }

    /// Lokale bouw (0.0.0-…) of geen repository bekend: geen updates.
    var isEnabled: Bool {
        guard repository != nil, let v = AppVersion(currentVersion) else { return false }
        return !v.isDevelopmentBuild
    }

    func start() {
        guard isEnabled else {
            Log.info("[Update] uit (versie \(currentVersion), repository \(repository ?? "onbekend"))")
            return
        }
        // Niet meteen bij het opstarten: eerst de verbinding met de server.
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in self?.checkIfDue() }
        // Elk uur kijken of er een dag voorbij is (een Mac die sliep, mist zo niets).
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkIfDue() }
        }
    }

    private func checkIfDue() {
        if UpdatePolicy.isDue(lastCheck: lastCheck, now: Date()) { check(userInitiated: false) }
    }

    // MARK: Zoeken

    func check(userInitiated: Bool) {
        guard isEnabled, let repo = repository else { return }
        switch state {
        case .checking, .installing: return
        case .idle, .available: break
        }
        let previous = state
        state = .checking
        lastCheck = Date()
        Task {
            let result = await Self.fetchLatest(repository: repo)
            switch result {
            case .success(let release?) where UpdatePolicy.isNewer(release.version, than: currentVersion):
                Log.info("[Update] nieuwe versie beschikbaar: \(release.version) (nu \(currentVersion))")
                state = .available(release)
            case .success(let release):
                state = .idle
                Log.info("[Update] up-to-date (nu \(currentVersion), nieuwste release \(release?.version.description ?? "geen"))")
                if userInitiated {
                    alert("Je hebt de nieuwste versie",
                          "Praktijk Beller en Deurbel \(currentVersion) is de nieuwste versie.")
                }
            case .failure(let error):
                // Een eerder gevonden update blijft aangeboden.
                state = previous
                Log.info("[Update] zoeken mislukt: \(error.message)")
                if userInitiated { alert("Zoeken naar updates mislukt", error.message) }
            }
        }
    }

    private static func fetchLatest(repository: String) async -> Result<ReleaseInfo?, UpdateError> {
        guard let url = URL(string: "https://api.github.com/repos/\(repository)/releases/latest") else {
            return .failure(UpdateError("ongeldige repository"))
        }
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        req.setValue("PraktijkBellerEnDeurbel-Updater", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 404 { return .success(nil) }   // nog geen release
            guard status == 200 else { return .failure(UpdateError("GitHub gaf HTTP \(status)")) }
            guard let release = ReleaseInfo.parse(data) else {
                return .failure(UpdateError("de nieuwste release bevat geen zip van de app"))
            }
            return .success(release)
        } catch {
            return .failure(UpdateError("GitHub onbereikbaar: \(error.localizedDescription)"))
        }
    }

    // MARK: Installeren

    func install() {
        guard case .available(let release) = state else { return }
        let appURL = Bundle.main.bundleURL
        if appURL.path.contains("/AppTranslocation/") {
            alert("Update kan niet geïnstalleerd worden",
                  "macOS draait de app vanaf een tijdelijke, afgeschermde plek. Sleep de app eerst naar de map Programma's (/Applications), open ze van daar en probeer opnieuw.")
            return
        }
        let parent = appURL.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: parent.path) else {
            let answer = ask("Geen schrijfrechten",
                             "Deze gebruiker mag de app in \(parent.path) niet vervangen. Download de nieuwe versie zelf, of log in als beheerder en probeer opnieuw.",
                             ok: "Open downloadpagina")
            if answer, let page = release.pageURL { NSWorkspace.shared.open(page) }
            return
        }
        var text = "Praktijk Beller en Deurbel \(release.version) wordt gedownload en geïnstalleerd (nu \(currentVersion)). De app herstart daarna vanzelf."
        let notes = release.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !notes.isEmpty { text += "\n\n" + String(notes.prefix(600)) }
        guard ask("Update naar \(release.version) installeren?", text, ok: "Installeer") else { return }

        state = .installing(release, "Update \(release.version) downloaden…")
        Log.info("[Update] installeren van \(release.version) uit \(release.zipURL.absoluteString)")
        Task {
            do {
                let zip = try await Self.download(release.zipURL)
                state = .installing(release, "Update \(release.version) uitpakken…")
                let bundleID = Bundle.main.bundleIdentifier ?? ""
                let staged = try await Task.detached {
                    try Self.prepare(zip: zip, in: parent, expectedVersion: release.version, bundleID: bundleID)
                }.value
                // Niet herstarten midden in een oproep aan de deur.
                while !canRestartNow() {
                    state = .installing(release, "Update \(release.version) wacht tot de deurbel-popup dicht is…")
                    try await Task.sleep(nanoseconds: 3_000_000_000)
                }
                try Self.swap(staged: staged, current: appURL)
                Log.info("[Update] \(release.version) geïnstalleerd in \(appURL.path); herstarten")
                try Self.relaunch(appURL)
                NSApp.terminate(nil)
            } catch {
                let message = (error as? UpdateError)?.message ?? error.localizedDescription
                Log.info("[Update] installeren mislukt: \(message)")
                state = .available(release)
                alert("Update mislukt", "\(message)\n\nDe huidige versie blijft gewoon werken.")
            }
        }
    }

    private static func download(_ url: URL) async throws -> URL {
        var req = URLRequest(url: url, timeoutInterval: 120)
        req.setValue("PraktijkBellerEnDeurbel-Updater", forHTTPHeaderField: "User-Agent")
        let (tmp, response) = try await URLSession.shared.download(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            try? FileManager.default.removeItem(at: tmp)
            throw UpdateError("download gaf HTTP \(status)")
        }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("praktijk-update-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let zip = dir.appendingPathComponent("update.zip")
        try FileManager.default.moveItem(at: tmp, to: zip)
        return zip
    }

    /// Pakt de zip uit in een verborgen map naast de huidige app (zelfde volume,
    /// zodat het verwisselen een rename is) en controleert de nieuwe bundel.
    nonisolated private static func prepare(zip: URL, in parent: URL, expectedVersion: AppVersion,
                                            bundleID: String) throws -> URL {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: zip.deletingLastPathComponent()) }
        let stage = parent.appendingPathComponent(".praktijk-update-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        do {
            let unzip = run("/usr/bin/ditto", ["-x", "-k", zip.path, stage.path])
            guard unzip.status == 0 else { throw UpdateError("uitpakken mislukt: \(unzip.output)") }
            let apps = try fm.contentsOfDirectory(at: stage, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "app" }
            guard apps.count == 1, let app = apps.first else { throw UpdateError("geen app in de zip") }

            let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
            guard info?["CFBundleIdentifier"] as? String == bundleID else {
                throw UpdateError("de zip bevat een andere app")
            }
            guard let v = (info?["CFBundleShortVersionString"] as? String).flatMap(AppVersion.init),
                  v == expectedVersion else {
                throw UpdateError("de zip bevat niet versie \(expectedVersion)")
            }
            // Gedownloade bestanden kunnen een quarantaine-vlag dragen; dan
            // vraagt Gatekeeper bij het herstarten opnieuw "rechtsklik → Open".
            _ = run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", app.path])
            let verify = run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
            guard verify.status == 0 else { throw UpdateError("handtekening klopt niet: \(verify.output)") }
            return app
        } catch {
            try? fm.removeItem(at: stage)
            throw error
        }
    }

    /// Verwisselt de nieuwe en de huidige bundel in één stap (APFS). De
    /// draaiende app merkt daar niets van: haar code staat al in het geheugen.
    private static func swap(staged: URL, current: URL) throws {
        let stage = staged.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: stage) }   // ruimt de oude versie op
        if renamex_np(staged.path, current.path, UInt32(RENAME_SWAP)) == 0 { return }
        // Geen APFS (RENAME_SWAP niet ondersteund): twee renames, met terugweg.
        let old = stage.appendingPathComponent("old.app")
        guard rename(current.path, old.path) == 0 else {
            throw UpdateError("kan de huidige app niet verplaatsen (\(String(cString: strerror(errno))))")
        }
        guard rename(staged.path, current.path) == 0 else {
            let reason = String(cString: strerror(errno))
            _ = rename(old.path, current.path)
            throw UpdateError("kan de nieuwe app niet plaatsen (\(reason))")
        }
    }

    /// Hulpscript dat wacht tot deze app gestopt is en ze dan opnieuw opent.
    /// Gestart in een eigen sessie (POSIX_SPAWN_SETSID), zodat het niet
    /// samen met de app wordt afgesloten.
    private static func relaunch(_ app: URL) throws {
        let script = FileManager.default.temporaryDirectory
            .appendingPathComponent("praktijk-relaunch-\(UUID().uuidString).sh")
        try """
        #!/bin/sh
        # $1 = pid van de oude app, $2 = pad naar de app
        i=0
        while kill -0 "$1" 2>/dev/null && [ $i -lt 300 ]; do sleep 0.2; i=$((i+1)); done
        sleep 0.5
        /usr/bin/open "$2"
        rm -f "$0"

        """.write(to: script, atomically: true, encoding: .utf8)

        let args = ["/bin/sh", script.path, String(getpid()), app.path]
        let argv: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // POSIX_SPAWN_SETSID (0x0400) | POSIX_SPAWN_CLOEXEC_DEFAULT (0x4000):
        // eigen sessie, en geen open sockets/bestanden van de app meenemen.
        posix_spawnattr_setflags(&attr, Int16(0x0400 | 0x4000))
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        for fd: Int32 in [0, 1, 2] {
            posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", fd == 0 ? O_RDONLY : O_WRONLY, 0)
        }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, "/bin/sh", &actions, &attr, argv, environ)
        guard rc == 0 else { throw UpdateError("herstarten mislukt (\(String(cString: strerror(rc))))") }
    }

    nonisolated private static func run(_ tool: String, _ args: [String]) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        do { try p.run() } catch { return (-1, "\(error)") }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: Dialogen

    private func alert(_ title: String, _ text: String) {
        _ = ask(title, text, ok: "OK", cancel: nil)
    }

    private func ask(_ title: String, _ text: String, ok: String, cancel: String? = "Annuleer") -> Bool {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.addButton(withTitle: ok)
        if let cancel = cancel { a.addButton(withTitle: cancel) }
        NSApp.activate(ignoringOtherApps: true)
        return a.runModal() == .alertFirstButtonReturn
    }
}

struct UpdateError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}
