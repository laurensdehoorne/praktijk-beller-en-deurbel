import DeurbelCore
import Foundation

struct AppConfig: Equatable {
    static let defaultCamera = "http://192.168.4.10/video.jpg"
    static let defaultSound = "Blow"
    static let defaultCallerSound = "Glass"

    var serverURL = ""
    var apiToken = ""
    var cameraSnapshot = AppConfig.defaultCamera
    var timeout = 30          // popup sluit automatisch na zoveel seconden
    var sound = AppConfig.defaultSound

    // Welke functies deze Mac gebruikt (bv. de beller enkel aan de balie).
    var doorbellEnabled = true
    var callerEnabled = true
    var callerTimeout = 20
    var callerSound = AppConfig.defaultCallerSound
    var callerAsNotification = true   // macOS-melding i.p.v. eigen popup

    var features: Features { Features(doorbell: doorbellEnabled, caller: callerEnabled) }

    var isComplete: Bool { !serverURL.isEmpty && !apiToken.isEmpty }
}

/// Instellingen in UserDefaults, het token in de Keychain. Omgevingsvariabelen
/// (DEURBEL_SERVER, DEURBEL_TOKEN, CAMERA_SNAPSHOT) winnen, handig bij testen.
final class ConfigStore {
    private let defaults = UserDefaults.standard

    func load() -> AppConfig {
        migrateFromPythonApp()
        var c = AppConfig()
        c.serverURL = defaults.string(forKey: "server_url") ?? ""
        c.cameraSnapshot = defaults.string(forKey: "camera_snapshot") ?? AppConfig.defaultCamera
        if let t = defaults.object(forKey: "timeout") as? Int { c.timeout = t }
        c.timeout = min(300, max(5, c.timeout))
        c.sound = defaults.string(forKey: "sound") ?? AppConfig.defaultSound
        if defaults.object(forKey: "feature_doorbell") != nil {
            c.doorbellEnabled = defaults.bool(forKey: "feature_doorbell")
        }
        if defaults.object(forKey: "feature_caller") != nil {
            c.callerEnabled = defaults.bool(forKey: "feature_caller")
        }
        if let t = defaults.object(forKey: "caller_timeout") as? Int { c.callerTimeout = t }
        c.callerTimeout = min(300, max(5, c.callerTimeout))
        c.callerSound = defaults.string(forKey: "caller_sound") ?? AppConfig.defaultCallerSound
        if defaults.object(forKey: "caller_notification") != nil {
            c.callerAsNotification = defaults.bool(forKey: "caller_notification")
        }
        c.apiToken = Keychain.getToken()

        let env = ProcessInfo.processInfo.environment
        if let v = env["DEURBEL_SERVER"], !v.isEmpty { c.serverURL = v }
        if let v = env["DEURBEL_TOKEN"], !v.isEmpty { c.apiToken = v }
        if let v = env["CAMERA_SNAPSHOT"], !v.isEmpty { c.cameraSnapshot = v }
        c.serverURL = URLTools.normalize(c.serverURL)
        return c
    }

    func save(_ c: AppConfig) {
        defaults.set(URLTools.normalize(c.serverURL), forKey: "server_url")
        defaults.set(c.cameraSnapshot, forKey: "camera_snapshot")
        defaults.set(c.timeout, forKey: "timeout")
        defaults.set(c.sound, forKey: "sound")
        defaults.set(c.doorbellEnabled, forKey: "feature_doorbell")
        defaults.set(c.callerEnabled, forKey: "feature_caller")
        defaults.set(c.callerTimeout, forKey: "caller_timeout")
        defaults.set(c.callerSound, forKey: "caller_sound")
        defaults.set(c.callerAsNotification, forKey: "caller_notification")
        if c.apiToken.isEmpty {
            Keychain.deleteToken()
        } else if !Keychain.setToken(c.apiToken) {
            Log.info("[Config] token kon niet in de Keychain")
        }
    }

    /// Eenmalig: neem camera, sluittijd en geluid over uit de config.json van
    /// de vroegere Python-app (het HA-token is voor de server niet bruikbaar).
    private func migrateFromPythonApp() {
        guard !defaults.bool(forKey: "migrated_python_config") else { return }
        defaults.set(true, forKey: "migrated_python_config")
        let url = Log.directory.deletingLastPathComponent()
            .appendingPathComponent("Praktijk Deurbel/config.json")   // map van de Python-app
        guard let data = try? Data(contentsOf: url),
              let old = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return }
        if let v = old["camera_snapshot"] as? String, !v.isEmpty { defaults.set(v, forKey: "camera_snapshot") }
        if let v = old["timeout"] as? Int { defaults.set(v, forKey: "timeout") }
        if let v = old["sound"] as? String, !v.isEmpty { defaults.set(v, forKey: "sound") }
        if let v = old["server_url"] as? String, !v.isEmpty { defaults.set(v, forKey: "server_url") }
        Log.info("[Config] instellingen van de vorige app overgenomen")
    }
}

/// Het API-token is een sleutel tot de voordeur: in de Keychain, niet op schijf.
/// Via /usr/bin/security (zoals de vorige app), zodat macOS na een update van
/// de app (nieuwe ad-hoc-handtekening) niet opnieuw om toestemming vraagt.
enum Keychain {
    static let service = "Praktijk Beller en Deurbel"
    static let account = "api_token"

    static func getToken() -> String {
        let r = run(["find-generic-password", "-s", service, "-a", account, "-w"])
        return r.status == 0 ? r.output.trimmingCharacters(in: .whitespacesAndNewlines) : ""
    }

    @discardableResult
    static func setToken(_ token: String) -> Bool {
        // Via stdin (security -i) zodat het token niet in de proceslijst staat.
        let line = KeychainCommand.addLine(service: service, account: account,
                                           label: "Praktijk Beller en Deurbel — server-token",
                                           password: token)
        return run(["-i"], stdin: line).status == 0
    }

    static func deleteToken() {
        _ = run(["delete-generic-password", "-s", service, "-a", account])
    }

    private static func run(_ args: [String], stdin: String? = nil) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        let input = Pipe()
        p.standardInput = input
        do {
            try p.run()
        } catch {
            Log.info("[Keychain] security starten mislukt: \(error)")
            return (-1, "")
        }
        if let stdin = stdin { input.fileHandleForWriting.write(Data(stdin.utf8)) }
        try? input.fileHandleForWriting.close()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }
}
