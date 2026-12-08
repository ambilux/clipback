import AppKit
import Foundation
import UserNotifications

/// Checks GitHub for newer Clipback versions using the repository's permanent
/// numeric ID (never the username/slug), so a future GitHub rename cannot be
/// hijacked into pointing installed copies at someone else's repository.
enum UpdateChecker {
    /// Immutable GitHub repository ID for Clipback.
    static let repositoryID = 1488664365

    struct UpdateInfo: Equatable, Sendable {
        /// Unique identifier for this update (release tag or latest commit SHA).
        let id: String
        /// Short human-readable label, e.g. "v0.2" or "2 new commits".
        let label: String
        /// Validated https://github.com/... page to open when the user clicks Update.
        let url: URL
    }

    enum CheckResult: Equatable, Sendable {
        case upToDate
        case available(UpdateInfo)
        case failed(String)
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 20
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        return URLSession(configuration: config)
    }()

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1"
    }

    static var buildCommit: String? {
        guard let commit = Bundle.main.object(forInfoDictionaryKey: "ClipbackBuildCommit") as? String,
              isValidCommitSHA(commit) else { return nil }
        return commit
    }

    /// Checks the latest GitHub Release first; if the repo has no releases yet,
    /// falls back to comparing the installed build's git commit against the default branch.
    static func check() async -> CheckResult {
        switch await checkLatestRelease() {
        case .available(let info):
            return .available(info)
        case .upToDate:
            return .upToDate
        case .noReleases:
            return await checkNewerCommits()
        case .failed(let reason):
            return .failed(reason)
        }
    }

    private enum ReleaseCheck {
        case available(UpdateInfo)
        case upToDate
        case noReleases
        case failed(String)
    }

    private static func checkLatestRelease() async -> ReleaseCheck {
        guard let url = URL(string: "https://api.github.com/repositories/\(repositoryID)/releases/latest") else {
            return .failed("Invalid update URL")
        }
        do {
            let (data, response) = try await fetch(url)
            if response.statusCode == 404 { return .noReleases }
            guard response.statusCode == 200 else {
                return .failed("GitHub returned HTTP \(response.statusCode)")
            }
            let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
            guard !release.draft, !release.prerelease,
                  let pageURL = validatedGitHubURL(release.htmlURL) else {
                return .upToDate
            }
            if isVersion(release.tagName, newerThan: currentVersion) {
                return .available(UpdateInfo(id: release.tagName, label: release.tagName, url: pageURL))
            }
            return .upToDate
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private static func checkNewerCommits() async -> CheckResult {
        guard let commit = buildCommit else { return .upToDate }
        guard let url = URL(string: "https://api.github.com/repositories/\(repositoryID)/compare/\(commit)...HEAD") else {
            return .failed("Invalid update URL")
        }
        do {
            let (data, response) = try await fetch(url)
            // 404 means this local build commit isn't on GitHub yet (e.g. local dev build).
            if response.statusCode == 404 { return .upToDate }
            guard response.statusCode == 200 else {
                return .failed("GitHub returned HTTP \(response.statusCode)")
            }
            let diff = try JSONDecoder().decode(GitHubCompare.self, from: data)
            guard diff.aheadBy > 0,
                  let headSHA = diff.commits.last?.sha,
                  let pageURL = validatedGitHubURL(diff.htmlURL) else {
                return .upToDate
            }
            let label = diff.aheadBy == 1 ? "1 new commit" : "\(diff.aheadBy) new commits"
            return .available(UpdateInfo(id: headSHA, label: label, url: pageURL))
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private static func fetch(_ url: URL) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Clipback/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        return (data, http)
    }

    static func validatedGitHubURL(_ string: String) -> URL? {
        guard let url = URL(string: string),
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "github.com" else { return nil }
        return url
    }

    static func isVersion(_ candidate: String, newerThan current: String) -> Bool {
        let a = versionParts(candidate)
        let b = versionParts(current)
        let count = max(a.count, b.count)
        guard count > 0 else { return false }
        for i in 0..<count {
            let lhs = i < a.count ? a[i] : 0
            let rhs = i < b.count ? b[i] : 0
            if lhs != rhs { return lhs > rhs }
        }
        return false
    }

    private static func versionParts(_ raw: String) -> [Int] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .drop { $0 == "v" || $0 == "V" }
            .prefix { $0.isNumber || $0 == "." }
        return trimmed.split(separator: ".").compactMap { Int($0) }
    }

    private static func isValidCommitSHA(_ value: String) -> Bool {
        let hex = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
        return value.count >= 7 && value.count <= 40 && value.unicodeScalars.allSatisfy(hex.contains)
    }

    private struct GitHubRelease: Decodable {
        let tagName: String
        let htmlURL: String
        let draft: Bool
        let prerelease: Bool

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case htmlURL = "html_url"
            case draft, prerelease
        }
    }

    private struct GitHubCompare: Decodable {
        let aheadBy: Int
        let htmlURL: String
        let commits: [Commit]

        struct Commit: Decodable {
            let sha: String
        }

        enum CodingKeys: String, CodingKey {
            case aheadBy = "ahead_by"
            case htmlURL = "html_url"
            case commits
        }
    }
}

/// Delivers one macOS notification per newly discovered update and opens the
/// validated GitHub page when the user clicks the notification.
final class UpdateNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = UpdateNotifier()
    private static let urlKey = "updateURL"

    private var installed = false

    func install() {
        guard !installed, Bundle.main.bundleURL.pathExtension == "app" else { return }
        installed = true
        UNUserNotificationCenter.current().delegate = self
    }

    func notify(_ info: UpdateChecker.UpdateInfo) {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        install()
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = "Clipback Update Available"
            content.body = "A newer version (\(info.label)) is available on GitHub. Click to view it."
            content.sound = .default
            content.userInfo = [Self.urlKey: info.url.absoluteString]
            let request = UNNotificationRequest(identifier: "clipback.update.\(info.id)", content: content, trigger: nil)
            center.add(request)
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        if let raw = response.notification.request.content.userInfo[Self.urlKey] as? String,
           let url = UpdateChecker.validatedGitHubURL(raw) {
            DispatchQueue.main.async { NSWorkspace.shared.open(url) }
        }
        completionHandler()
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }
}
