import Foundation
import PicotermCore

enum UpdateChecks {
    static func run() -> Int {
        print("UpdateChecks:")
        var f = 0

        // SemanticVersion 解析与比较
        f += check(SemanticVersion("v0.1.3") == SemanticVersion(major: 0, minor: 1, patch: 3),
                   "parse v0.1.3")
        f += check(SemanticVersion("0.1.4")! > SemanticVersion("v0.1.3")!,
                   "0.1.4 > v0.1.3")
        f += check(SemanticVersion("0.2.0")! > SemanticVersion("0.1.9")!,
                   "0.2.0 > 0.1.9")
        f += check(SemanticVersion("1.0.0")! > SemanticVersion("0.9.9")!,
                   "1.0.0 > 0.9.9")
        f += check(SemanticVersion("1.2") == SemanticVersion(major: 1, minor: 2, patch: 0),
                   "parse 2-part version")
        f += check(SemanticVersion("0.1.4-beta.1") == SemanticVersion(major: 0, minor: 1, patch: 4),
                   "strip prerelease suffix")
        f += check(SemanticVersion("") == nil && SemanticVersion("abc") == nil,
                   "reject invalid versions")

        // JSON 解码 + 资产选择 + 评估
        let json = """
        {
          "tag_name": "v0.1.4",
          "name": "Picoterm v0.1.4",
          "body": "- 新增检查更新功能\\n- 自动下载并更新",
          "html_url": "https://github.com/lyxizq/Picoterm/releases/tag/v0.1.4",
          "draft": false,
          "prerelease": false,
          "assets": [
            {
              "name": "Picoterm-0.1.4-x86_64.zip",
              "browser_download_url": "https://example.com/x86_64.zip",
              "size": 5000000
            },
            {
              "name": "Picoterm-0.1.4-arm64.zip",
              "browser_download_url": "https://example.com/arm64.zip",
              "size": 4800000
            }
          ]
        }
        """
        if let release = try? JSONDecoder().decode(GitHubRelease.self, from: Data(json.utf8)) {
            let res = AppUpdateEvaluator.evaluate(currentVersion: "0.1.3", release: release, arch: "arm64")
            if case .available(let info) = res {
                f += check(info.latestVersion == "0.1.4", "detected latestVersion 0.1.4")
                f += check(info.assetName == "Picoterm-0.1.4-arm64.zip", "selected arm64 asset")
                f += check(info.downloadURL == "https://example.com/arm64.zip", "downloadURL matches")
                f += check(info.releaseNotes.contains("新增检查更新功能"), "releaseNotes preserved")
            } else {
                f += check(false, "expected .available, got \(res)")
            }

            let same = AppUpdateEvaluator.evaluate(currentVersion: "0.1.4", release: release, arch: "arm64")
            f += check(same == .upToDate(currentVersion: "0.1.4"), "same version is upToDate")

            let newer = AppUpdateEvaluator.evaluate(currentVersion: "0.2.0", release: release, arch: "arm64")
            f += check(newer == .upToDate(currentVersion: "0.2.0"), "local newer version is upToDate")
        } else {
            f += check(false, "decode GitHubRelease json")
        }

        // draft / prerelease 忽略
        let draftRelease = GitHubRelease(tagName: "v0.9.0", name: "draft", body: "",
                                         htmlURL: "https://example.com", draft: true, prerelease: false, assets: [])
        f += check(AppUpdateEvaluator.evaluate(currentVersion: "0.1.3", release: draftRelease) == .upToDate(currentVersion: "0.1.3"),
                   "draft release ignored")

        // Atom feed 回退解析
        let atom = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <entry>
            <link rel="alternate" type="text/html" href="https://github.com/lyxizq/Picoterm/releases/tag/v0.1.5"/>
            <title>Picoterm v0.1.5</title>
            <content type="html">&lt;h2&gt;更新&lt;/h2&gt;&lt;ul&gt;&lt;li&gt;修复 403 限流回退&lt;/li&gt;&lt;/ul&gt;</content>
          </entry>
        </feed>
        """
        if let parsed = GitHubAtomFeedParser.parseLatestRelease(data: Data(atom.utf8), arch: "arm64") {
            f += check(parsed.tagName == "v0.1.5", "atom tagName v0.1.5")
            f += check(parsed.body.contains("修复 403 限流回退"), "atom body extracted")
            f += check(parsed.assets.first?.browserDownloadURL == "https://github.com/lyxizq/Picoterm/releases/download/v0.1.5/Picoterm-0.1.5-arm64.zip",
                       "atom downloadURL constructed")
        } else {
            f += check(false, "parse atom feed")
        }

        return f
    }
}
