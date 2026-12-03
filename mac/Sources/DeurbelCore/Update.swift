import Foundation

// MARK: - Versies vergelijken (zelf-update)

/// Versienummer zoals de release-workflow het zet: "2.1.0" uit tag "v2.1.0".
/// Volgt SemVer: een versie met achtervoegsel ("2.1.0-beta", "0.0.0-dev") is
/// ouder dan dezelfde versie zonder.
public struct AppVersion: Comparable, Equatable, Sendable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int
    public let prerelease: [String]

    /// "v2.1", "2.1.0", " V2.1.0-rc.1 " -> geldig; "dev", "2.x" -> nil.
    public init?(_ raw: String) {
        var s = Substring(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        if s.first == "v" || s.first == "V" { s = s.dropFirst() }
        // Build-metadata ("+abc") telt niet mee voor de volgorde.
        if let plus = s.firstIndex(of: "+") { s = s[..<plus] }
        var pre: [String] = []
        if let dash = s.firstIndex(of: "-") {
            pre = s[s.index(after: dash)...].split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            s = s[..<dash]
            if pre.contains(where: \.isEmpty) { return nil }
        }
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var nums: [Int] = []
        for p in parts {
            guard !p.isEmpty, p.allSatisfy(\.isASCII), let n = Int(p), n >= 0 else { return nil }
            nums.append(n)
        }
        while nums.count < 3 { nums.append(0) }
        major = nums[0]; minor = nums[1]; patch = nums[2]
        prerelease = pre
    }

    /// Een lokale bouw ("0.0.0-dev", "0.0.0-abc1234") zoekt niet vanzelf naar updates.
    public var isDevelopmentBuild: Bool { major == 0 && minor == 0 && patch == 0 }

    public var description: String {
        "\(major).\(minor).\(patch)" + (prerelease.isEmpty ? "" : "-" + prerelease.joined(separator: "."))
    }

    public static func < (a: AppVersion, b: AppVersion) -> Bool {
        if a.major != b.major { return a.major < b.major }
        if a.minor != b.minor { return a.minor < b.minor }
        if a.patch != b.patch { return a.patch < b.patch }
        // Zonder achtervoegsel is nieuwer dan met.
        if a.prerelease.isEmpty || b.prerelease.isEmpty { return !a.prerelease.isEmpty && b.prerelease.isEmpty }
        for (x, y) in zip(a.prerelease, b.prerelease) where x != y {
            switch (Int(x), Int(y)) {
            case let (nx?, ny?): return nx < ny
            case (_?, nil): return true      // numeriek < tekst
            case (nil, _?): return false
            default: return x < y
            }
        }
        return a.prerelease.count < b.prerelease.count
    }
}

// MARK: - GitHub Release

/// Het deel van `GET /repos/<owner>/<repo>/releases/latest` dat de updater nodig heeft.
public struct ReleaseInfo: Equatable, Sendable {
    public let version: AppVersion
    public let tag: String
    public let zipURL: URL
    public let pageURL: URL?
    public let notes: String

    /// De zip die de release-workflow publiceert: "Praktijk-Beller-en-Deurbel-v2.1.0.zip".
    public static let assetPrefix = "Praktijk-Beller-en-Deurbel-"

    /// nil als de JSON geen bruikbare release is (concept, voorpublicatie,
    /// onleesbare tag of geen zip van de app).
    public static func parse(_ data: Data) -> ReleaseInfo? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = obj["tag_name"] as? String,
              let version = AppVersion(tag),
              obj["draft"] as? Bool != true,
              obj["prerelease"] as? Bool != true,
              let assets = obj["assets"] as? [[String: Any]]
        else { return nil }
        let zip = assets.first { asset in
            guard let name = asset["name"] as? String else { return false }
            return name.hasPrefix(assetPrefix) && name.lowercased().hasSuffix(".zip")
        }
        guard let urlString = zip?["browser_download_url"] as? String,
              let url = URL(string: urlString), url.scheme == "https"
        else { return nil }
        return ReleaseInfo(version: version, tag: tag, zipURL: url,
                           pageURL: (obj["html_url"] as? String).flatMap(URL.init(string:)),
                           notes: obj["body"] as? String ?? "")
    }
}

public enum UpdatePolicy {
    /// Hoe vaak de app vanzelf kijkt (de timer tikt vaker, zodat een Mac die
    /// sliep niet een hele extra dag wacht).
    public static let checkInterval: TimeInterval = 24 * 60 * 60

    /// Is de release nieuwer dan wat er draait? Een onleesbare eigen versie
    /// (bv. "dev") krijgt nooit een update aangeboden.
    public static func isNewer(_ release: AppVersion, than current: String) -> Bool {
        guard let mine = AppVersion(current) else { return false }
        return mine < release
    }

    public static func isDue(lastCheck: Date?, now: Date, interval: TimeInterval = checkInterval) -> Bool {
        guard let last = lastCheck else { return true }
        // Klok achteruit gezet: dan ook opnieuw kijken.
        return now.timeIntervalSince(last) >= interval || now < last
    }

    /// "owner/repo" zoals build_app.sh het in Info.plist zet; al het andere
    /// (leeg, "__UPDATE_REPO__", een volledige URL) schakelt updates uit.
    public static func isValidRepository(_ s: String) -> Bool {
        let parts = s.split(separator: "/", omittingEmptySubsequences: false)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        return parts.count == 2 && parts.allSatisfy { p in
            !p.isEmpty && p != "." && p != ".." && p.unicodeScalars.allSatisfy { $0.isASCII && allowed.contains($0) }
        }
    }
}
