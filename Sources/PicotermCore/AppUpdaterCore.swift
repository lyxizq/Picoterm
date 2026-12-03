import Foundation

/// 语义化版本号（如 "0.1.3"、"v0.1.4"），用于比较当前版本与 GitHub Release 版本。
public struct SemanticVersion: Comparable, Equatable, Sendable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int

    public init(major: Int, minor: Int, patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    /// 解析形如 "v0.1.3" / "0.1.3" / "1.2" / "1.2.3-beta.1" 的版本字符串；非法格式返回 nil。
    public init?(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let stripped = (trimmed.hasPrefix("v") || trimmed.hasPrefix("V"))
            ? String(trimmed.dropFirst())
            : trimmed
        // 忽略 -prerelease 与 +build 后缀，仅取主版本段
        let core = stripped.split(whereSeparator: { $0 == "-" || $0 == "+" }).first.map(String.init) ?? stripped
        let parts = core.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var nums: [Int] = []
        for p in parts {
            guard !p.isEmpty, let n = Int(p), n >= 0 else { return nil }
            nums.append(n)
        }
        self.major = nums[0]
        self.minor = nums.count > 1 ? nums[1] : 0
        self.patch = nums.count > 2 ? nums[2] : 0
    }

    public var description: String { "\(major).\(minor).\(patch)" }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }
}

/// GitHub Releases API (`/repos/{owner}/{repo}/releases/latest`) 响应模型。
public struct GitHubRelease: Decodable, Sendable {
    public struct Asset: Decodable, Sendable {
        public let name: String
        public let browserDownloadURL: String
        public let size: Int64

        enum CodingKeys: String, CodingKey {
            case name
            case browserDownloadURL = "browser_download_url"
            case size
        }

        public init(name: String, browserDownloadURL: String, size: Int64) {
            self.name = name
            self.browserDownloadURL = browserDownloadURL
            self.size = size
        }
    }

    public let tagName: String
    public let name: String
    public let body: String
    public let htmlURL: String
    public let draft: Bool
    public let prerelease: Bool
    public let assets: [Asset]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name
        case body
        case htmlURL = "html_url"
        case draft
        case prerelease
        case assets
    }

    public init(tagName: String, name: String, body: String, htmlURL: String,
                draft: Bool = false, prerelease: Bool = false, assets: [Asset]) {
        self.tagName = tagName
        self.name = name
        self.body = body
        self.htmlURL = htmlURL
        self.draft = draft
        self.prerelease = prerelease
        self.assets = assets
    }
}

/// 可用更新信息（传给 UI 展示更新日志并驱动下载）。
public struct UpdateReleaseInfo: Equatable, Sendable {
    public let currentVersion: String
    public let latestVersion: String
    public let tagName: String
    public let releaseNotes: String
    public let htmlURL: String
    public let assetName: String?
    public let downloadURL: String?
    public let assetSize: Int64

    public init(currentVersion: String, latestVersion: String, tagName: String,
                releaseNotes: String, htmlURL: String,
                assetName: String?, downloadURL: String?, assetSize: Int64) {
        self.currentVersion = currentVersion
        self.latestVersion = latestVersion
        self.tagName = tagName
        self.releaseNotes = releaseNotes
        self.htmlURL = htmlURL
        self.assetName = assetName
        self.downloadURL = downloadURL
        self.assetSize = assetSize
    }
}

public enum UpdateCheckResult: Equatable, Sendable {
    case upToDate(currentVersion: String)
    case available(UpdateReleaseInfo)
}

public enum AppUpdateEvaluator {
    /// 从 Release 资产列表中挑出最匹配当前架构的 .zip 安装包。
    public static func selectAsset(from assets: [GitHubRelease.Asset], arch: String = currentArch) -> GitHubRelease.Asset? {
        let zips = assets.filter { $0.name.lowercased().hasSuffix(".zip") }
        guard !zips.isEmpty else { return nil }
        let needle = arch.lowercased()
        if let exact = zips.first(where: { $0.name.lowercased().contains(needle) }) {
            return exact
        }
        return zips.first
    }

    public static var currentArch: String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "universal"
        #endif
    }

    /// 比较当前版本与 GitHub 最新 Release；draft / prerelease 或版本号不高于当前均视为已是最新。
    public static func evaluate(currentVersion: String,
                                release: GitHubRelease,
                                arch: String = currentArch) -> UpdateCheckResult {
        guard !release.draft, !release.prerelease,
              let cur = SemanticVersion(currentVersion),
              let latest = SemanticVersion(release.tagName),
              latest > cur else {
            return .upToDate(currentVersion: currentVersion)
        }
        let asset = selectAsset(from: release.assets, arch: arch)
        let notes = release.body.trimmingCharacters(in: .whitespacesAndNewlines)
        return .available(UpdateReleaseInfo(
            currentVersion: cur.description,
            latestVersion: latest.description,
            tagName: release.tagName,
            releaseNotes: notes,
            htmlURL: release.htmlURL,
            assetName: asset?.name,
            downloadURL: asset?.browserDownloadURL,
            assetSize: asset?.size ?? 0
        ))
    }
}
