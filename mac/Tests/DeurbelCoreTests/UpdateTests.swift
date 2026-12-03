import Foundation
import Testing
@testable import DeurbelCore

@Suite struct AppVersionTests {
    @Test func parsing() {
        #expect(AppVersion("2.1.0")?.description == "2.1.0")
        #expect(AppVersion(" v2.1 ")?.description == "2.1.0")
        #expect(AppVersion("V3")?.description == "3.0.0")
        #expect(AppVersion("2.1.0-rc.1+build5")?.description == "2.1.0-rc.1")
        #expect(AppVersion("dev") == nil)
        #expect(AppVersion("") == nil)
        #expect(AppVersion("2.x") == nil)
        #expect(AppVersion("1.2.3.4") == nil)
        #expect(AppVersion("1..2") == nil)
        #expect(AppVersion("1.2.3-") == nil)
        #expect(AppVersion("-1.2.3") == nil)
    }

    @Test func ordering() {
        func lt(_ a: String, _ b: String) -> Bool { AppVersion(a)! < AppVersion(b)! }
        #expect(lt("2.0.0", "2.0.1"))
        #expect(lt("2.0.9", "2.1.0"))
        #expect(lt("2.9.9", "10.0.0"))          // numeriek, niet als tekst
        #expect(lt("2.1.0-beta", "2.1.0"))
        #expect(lt("2.1.0-alpha", "2.1.0-beta"))
        #expect(lt("2.1.0-rc.2", "2.1.0-rc.10"))
        #expect(lt("2.1.0-rc", "2.1.0-rc.1"))
        #expect(lt("2.1.0-1", "2.1.0-alpha"))
        #expect(!lt("2.1.0", "2.1.0"))
        #expect(AppVersion("v2.1") == AppVersion("2.1.0"))
    }

    @Test func developmentBuilds() {
        #expect(AppVersion("0.0.0-dev")!.isDevelopmentBuild)
        #expect(AppVersion("0.0.0-abc1234")!.isDevelopmentBuild)
        #expect(!AppVersion("2.0.0")!.isDevelopmentBuild)
    }
}

@Suite struct UpdatePolicyTests {
    @Test func isNewer() {
        let release = AppVersion("v2.2.0")!
        #expect(UpdatePolicy.isNewer(release, than: "2.1.9"))
        #expect(UpdatePolicy.isNewer(release, than: "2.2.0-beta"))
        #expect(!UpdatePolicy.isNewer(release, than: "2.2.0"))
        #expect(!UpdatePolicy.isNewer(release, than: "2.3.0"))
        #expect(!UpdatePolicy.isNewer(release, than: "dev"))
    }

    @Test func isDue() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(UpdatePolicy.isDue(lastCheck: nil, now: now))
        #expect(!UpdatePolicy.isDue(lastCheck: now.addingTimeInterval(-3600), now: now))
        #expect(UpdatePolicy.isDue(lastCheck: now.addingTimeInterval(-UpdatePolicy.checkInterval), now: now))
        #expect(UpdatePolicy.isDue(lastCheck: now.addingTimeInterval(60), now: now))   // klok terug
    }

    @Test func repository() {
        #expect(UpdatePolicy.isValidRepository("laurensdehoorne/praktijk-beller-en-deurbel"))
        #expect(UpdatePolicy.isValidRepository("a_b/c.d"))
        #expect(!UpdatePolicy.isValidRepository(""))
        #expect(!UpdatePolicy.isValidRepository("__UPDATE_REPO__"))
        #expect(!UpdatePolicy.isValidRepository("owner/repo/extra"))
        #expect(!UpdatePolicy.isValidRepository("owner/"))
        #expect(!UpdatePolicy.isValidRepository("owner/.."))
        #expect(!UpdatePolicy.isValidRepository("https://github.com/o/r"))
        #expect(!UpdatePolicy.isValidRepository("o/r?x=1"))
    }
}

@Suite struct ReleaseInfoTests {
    private func json(tag: String = "v2.2.0", draft: Bool = false, prerelease: Bool = false,
                      assets: String? = nil) -> Data {
        let a = assets ?? #"""
        [{"name": "notes.txt", "browser_download_url": "https://github.com/o/r/releases/download/v2.2.0/notes.txt"},
         {"name": "Praktijk-Beller-en-Deurbel-v2.2.0.zip", "browser_download_url": "https://github.com/o/r/releases/download/v2.2.0/Praktijk-Beller-en-Deurbel-v2.2.0.zip"}]
        """#
        return Data(#"""
        {"tag_name": "\#(tag)", "draft": \#(draft), "prerelease": \#(prerelease),
         "html_url": "https://github.com/o/r/releases/tag/\#(tag)", "body": "Wat is nieuw", "assets": \#(a)}
        """#.utf8)
    }

    @Test func parsesLatestRelease() throws {
        let r = try #require(ReleaseInfo.parse(json()))
        #expect(r.version == AppVersion("2.2.0"))
        #expect(r.tag == "v2.2.0")
        #expect(r.zipURL.lastPathComponent == "Praktijk-Beller-en-Deurbel-v2.2.0.zip")
        #expect(r.pageURL?.absoluteString == "https://github.com/o/r/releases/tag/v2.2.0")
        #expect(r.notes == "Wat is nieuw")
    }

    @Test func rejectsUnusableReleases() {
        #expect(ReleaseInfo.parse(json(draft: true)) == nil)
        #expect(ReleaseInfo.parse(json(prerelease: true)) == nil)
        #expect(ReleaseInfo.parse(json(tag: "nightly")) == nil)
        #expect(ReleaseInfo.parse(json(assets: "[]")) == nil)
        #expect(ReleaseInfo.parse(json(assets: #"[{"name": "Praktijk-Beller-en-Deurbel-v2.2.0.zip", "browser_download_url": "http://insecure/x.zip"}]"#)) == nil)
        #expect(ReleaseInfo.parse(Data("{\"message\": \"Not Found\"}".utf8)) == nil)
        #expect(ReleaseInfo.parse(Data("<html>".utf8)) == nil)
    }
}
