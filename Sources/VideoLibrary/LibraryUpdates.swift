import AppKit
import Foundation
import SwiftUI

struct LibraryReleaseVersion: Comparable {
    let parts: [Int]

    init?(_ value: String) {
        let tag = value.hasPrefix("v") ? value.dropFirst() : value[...]
        let numbers = tag.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(numbers.count),
              numbers.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }),
              numbers.compactMap({ Int($0) }).count == numbers.count else { return nil }
        parts = numbers.compactMap { Int($0) } + Array(repeating: 0, count: 4 - numbers.count)
    }

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.parts.lexicographicallyPrecedes(rhs.parts) }
}

struct LibraryReleaseSource {
    let repository: String

    init?(_ repository: String?) {
        guard let repository,
              repository.range(of: #"^[A-Za-z0-9-]+/[A-Za-z0-9_.-]+$"#, options: .regularExpression) != nil,
              !repository.hasSuffix("/."), !repository.hasSuffix("/..") else { return nil }
        self.repository = repository
    }

    var site: URL { URL(string: "https://github.com/\(repository)")! }
    var latest: URL { site.appendingPathComponent("releases/latest") }
    var api: URL { URL(string: "https://api.github.com/repos/\(repository)/releases/latest")! }

    func release(at url: URL) -> (String, LibraryReleaseVersion)? {
        guard let address = URLComponents(url: url, resolvingAgainstBaseURL: false),
              address.scheme == "https", address.host?.lowercased() == "github.com", address.port == nil,
              address.user == nil, address.password == nil, address.query == nil, address.fragment == nil else { return nil }
        let components = url.pathComponents
        guard components.count == 6,
              components[1...2].joined(separator: "/").caseInsensitiveCompare(repository) == .orderedSame,
              components[3] == "releases", components[4] == "tag",
              let version = LibraryReleaseVersion(components[5]) else { return nil }
        return (components[5], version)
    }
}

@MainActor
final class LibraryUpdates: ObservableObject {
    enum Result {
        case trial, current, empty, failed, limited, available(String, URL)

        var message: String {
            switch self {
            case .trial: VL("当前为本地试用版。请通过原交付渠道获取更新。")
            case .current: VL("当前已是最新版。")
            case .empty: VL("暂无正式版本。")
            case .failed: VL("无法检查更新。请检查网络连接后重试。")
            case .limited: VL("更新服务暂时限流，请稍后重试。")
            case .available(let tag, _): VL("发现新版 \(tag)。可打开正式发布页查看。")
            }
        }
    }

    let source: LibraryReleaseSource?
    let current: String
    @Published private(set) var checking = false
    @Published private(set) var newerVersion: URL?
    @Published var notice: Result?
    private var wantsNotice = false
    private var checkedAt: Date?
    private var shownTag: String?
    private let session: URLSession
    private let defaults: UserDefaults

    init(repository: String? = Bundle.main.object(forInfoDictionaryKey: "VideoLocatorReleaseRepository") as? String,
         current: String = LibraryAppMetadata.release, defaults: UserDefaults = .standard, session: URLSession? = nil) {
        source = LibraryReleaseSource(repository)
        self.current = current
        self.defaults = defaults
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 15
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        self.session = session ?? URLSession(configuration: configuration, delegate: NoReleaseRedirect(), delegateQueue: nil)
    }

    func check(manual: Bool = false) {
        guard let source else { if manual { notice = .trial }; return }
        if checking { wantsNotice = wantsNotice || manual; return }
        if defaults.double(forKey: backoffKey(source)) > Date().timeIntervalSince1970 {
            if manual { notice = .limited }
            return
        }
        if !manual, let checkedAt, Date().timeIntervalSince(checkedAt) < 12 * 3600 { return }
        wantsNotice = manual
        checking = true
        Task {
            let result = await fetch(source)
            checking = false
            if case .failed = result {} else { checkedAt = Date() }
            switch result {
            case .available(let tag, let page):
                newerVersion = page
                if wantsNotice || shownTag != tag { notice = result }
                shownTag = tag
            case .current, .empty:
                newerVersion = nil
                if wantsNotice { notice = result }
            default:
                if wantsNotice { notice = result }
            }
            wantsNotice = false
        }
    }

    private func backoffKey(_ source: LibraryReleaseSource) -> String {
        "updateBackoff." + source.repository.lowercased()
    }

    private func limited(_ response: HTTPURLResponse, source: LibraryReleaseSource) -> Bool {
        let retry = response.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
        let reset = response.value(forHTTPHeaderField: "X-RateLimit-Reset").flatMap(TimeInterval.init)
        guard response.statusCode == 429 || (response.statusCode == 403 &&
            (retry != nil || response.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0")) else { return false }
        let now = Date().timeIntervalSince1970
        defaults.set(max(now + 60, now + (retry ?? 0), reset ?? 0), forKey: backoffKey(source))
        return true
    }

    private func fetch(_ source: LibraryReleaseSource) async -> Result {
        guard let installed = LibraryReleaseVersion(current) else { return .failed }
        func compare(_ url: URL) -> Result? {
            guard let (tag, version) = source.release(at: url) else { return nil }
            return version > installed ? .available(tag, url) : .current
        }
        do {
            var request = URLRequest(url: source.latest)
            request.httpMethod = "HEAD"
            let (_, response) = try await session.data(for: request)
            guard let head = response as? HTTPURLResponse else { return .failed }
            if limited(head, source: source) { return .limited }
            if (300..<400).contains(head.statusCode), let location = head.value(forHTTPHeaderField: "Location") {
                guard let url = URL(string: location, relativeTo: source.latest)?.absoluteURL else { return .failed }
                return compare(url) ?? .failed
            }
            let (data, reply) = try await session.data(from: source.api)
            guard let api = reply as? HTTPURLResponse else { return .failed }
            if limited(api, source: source) { return .limited }
            if api.statusCode == 404 { return .empty }
            guard api.statusCode == 200, data.count < 1_000_000,
                  let release = try? JSONDecoder().decode(GitHubRelease.self, from: data) else { return .failed }
            if release.draft || release.prerelease { return .empty }
            guard source.release(at: release.html_url)?.0 == release.tag_name else { return .failed }
            return compare(release.html_url) ?? .failed
        } catch {
            return .failed
        }
    }

    private struct GitHubRelease: Decodable {
        let tag_name: String
        let html_url: URL
        let draft: Bool
        let prerelease: Bool
    }
}

private final class NoReleaseRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
