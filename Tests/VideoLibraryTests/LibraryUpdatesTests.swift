import XCTest
@testable import VideoLibrary

final class LibraryUpdatesTests: XCTestCase {
    func testOnlyStableVersionsFromTheConfiguredRepositoryAreAccepted() throws {
        let source = try XCTUnwrap(LibraryReleaseSource("fixture/VideoLocator"))
        XCTAssertEqual(source.latest.absoluteString, "https://github.com/fixture/VideoLocator/releases/latest")
        XCTAssertEqual(source.release(at: URL(string: "https://github.com/fixture/VideoLocator/releases/tag/v0.10.3")!)?.0, "v0.10.3")
        XCTAssertGreaterThan(try XCTUnwrap(LibraryReleaseVersion("0.10.3")), try XCTUnwrap(LibraryReleaseVersion("0.9.20")))
        XCTAssertEqual(LibraryReleaseVersion("0.3"), LibraryReleaseVersion("v0.3.0"))
        for suffix in ["v0.3.70-beta.1", "latest", "v0.3.70?from=other", "v0.3.70/more"] {
            XCTAssertNil(source.release(at: URL(string: "https://github.com/fixture/VideoLocator/releases/tag/" + suffix)!))
        }
        XCTAssertNil(source.release(at: URL(string: "https://github.com/fixture/Other/releases/tag/v0.3.70")!))
        XCTAssertNil(source.release(at: URL(string: "https://example.test/fixture/VideoLocator/releases/tag/v0.3.70")!))
        XCTAssertNil(LibraryReleaseSource("fixture/.."))
    }

    @MainActor
    func testTrialAndOfficialUpdateStates() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ReleaseProtocol.self]
        let session = URLSession(configuration: config)
        let name = "VideoLocatorUpdateTest." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        func updates(_ repo: String?, installed: String = "0.3.67") -> LibraryUpdates {
            LibraryUpdates(repository: repo, current: installed, defaults: defaults, session: session)
        }
        let trial = updates(nil)
        trial.check()
        XCTAssertNil(trial.notice)
        trial.check(manual: true)
        guard case .trial? = trial.notice else { return XCTFail("Expected the local trial notice") }

        let stable = updates("stable/VideoLocator")
        stable.check()
        stable.check(manual: true)
        try await settled(stable)
        guard case .available("v0.4.0", _)? = stable.notice else { return XCTFail("Expected a stable update") }

        let installed = updates("stable/VideoLocator", installed: "0.4.0")
        installed.check(manual: true)
        try await settled(installed)
        guard case .current? = installed.notice else { return XCTFail("Expected up-to-date state") }

        let empty = updates("empty/VideoLocator")
        empty.check(manual: true)
        try await settled(empty)
        guard case .empty? = empty.notice else { return XCTFail("Expected no formal release") }

        let offline = updates("offline/VideoLocator")
        offline.check(manual: true)
        try await settled(offline)
        guard case .failed? = offline.notice else { return XCTFail("Expected a failed check") }

        let limited = updates("limited/VideoLocator")
        limited.check(manual: true)
        try await settled(limited)
        guard case .limited? = limited.notice else { return XCTFail("Expected a rate limit") }
        let reopened = updates("limited/VideoLocator")
        reopened.check(manual: true)
        XCTAssertFalse(reopened.checking)
        guard case .limited? = reopened.notice else { return XCTFail("Expected persistent backoff") }
    }

    @MainActor
    private func settled(_ updates: LibraryUpdates) async throws {
        for _ in 0..<150 {
            if !updates.checking { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Update check did not finish")
    }
}

private final class ReleaseProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        let status: Int
        let headers: [String: String]
        switch (url.pathComponents.contains("stable"), url.pathComponents.contains("limited")) {
        case (true, _):
            status = 302
            headers = ["Location": "https://github.com/stable/VideoLocator/releases/tag/v0.4.0"]
        case (_, true):
            status = 429
            headers = ["Retry-After": "120"]
        default:
            if url.pathComponents.contains("offline") {
                client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
                return
            }
            status = 404
            headers = [:]
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
}
